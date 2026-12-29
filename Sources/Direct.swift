import AVKit
import SwiftUI
import CoreAudio
import os

private let streamLog = Logger(subsystem: "io.github.bymaer.airsync", category: "stream")

struct AirPicker: NSViewRepresentable {
    let player: AVPlayer
    func makeNSView(context: Context) -> AVRoutePickerView {
        let picker = AVRoutePickerView(frame: .zero)
        picker.player = player
        return picker
    }
    func updateNSView(_ picker: AVRoutePickerView, context: Context) {}
}

func systemOutput() -> AudioObjectID {
    caGet(systemObject, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
}

struct DelayProfiles {
    let defaults: UserDefaults
    func key(_ uid: String, _ receiver: String) -> String {
        "directDelay.\(uid.utf8.count).\(uid).\(receiver)"
    }
    func value(_ uid: String, _ receiver: String) -> Double {
        let stored = defaults.object(forKey: key(uid, receiver)) as? Double
        let legacy = defaults.object(forKey: "delayMs") as? Double
        return max(0, min(5800, stored ?? legacy ?? 1942))
    }
    func trim(_ uid:String, _ receiver:String) -> Double {
        defaults.double(forKey:key(uid,receiver)+".trim")
    }
    func saveTrim(_ value:Double, _ uid:String, _ receiver:String) {
        guard !uid.isEmpty else { return }
        defaults.set(value,forKey:key(uid,receiver)+".trim")
    }
    func save(_ delay: Double, _ uid: String, _ receiver: String) {
        guard !uid.isEmpty, (0...5800).contains(delay) else { return }
        defaults.set(delay, forKey: key(uid, receiver))
    }
}

// Owned by the render callback. Only atomic control values cross threads.
final class DirectMix {
    let queue = as_make()!
    let includeLocal: Bool
    let hasSecond: Bool
    private let trigger = UnsafeMutablePointer<Float>.allocate(capacity: 1)
    private let duck = UnsafeMutablePointer<Float>.allocate(capacity:1)
    private let fadeStep: Float
    private var target: Float = 1
    private(set) var musicGain: Float = 1
    static let quiet: Float = 0.063095734 // -24 dB
    func setDucking(_ active:Bool) { as_storef(duck,active ? Self.quiet : 1) }
    private let train: [Float]
    private var cursor: Int

    init(rate: Double, local: Bool, second: Bool) {
        includeLocal = local
        hasSecond = second
        fadeStep = 1 / Float(rate * 0.18)
        duck.initialize(to:1)
        trigger.initialize(to: 0)
        var samples = [Float](repeating: 0, count: Int(rate * 1.5))
        let chirp = makeChirp(sampleRate: rate, amplitude: chirpPeak)
        for t in chirpPattern {
            let start = Int(t * rate)
            samples.replaceSubrange(start..<(start + chirp.count), with: chirp)
        }
        train = samples
        cursor = samples.count
    }
    deinit { free(queue); trigger.deallocate(); duck.deallocate() }
    func ping() { as_storef(trigger, 1) }
    func cancelPing() { as_storef(trigger, -1) }
    func begin() {
        target = as_loadf(duck)
        let request = as_exchangef(trigger,0)
        if request > 0 { cursor = 0 }
        if request < 0 { cursor = train.count }
    }

    // Inject the same reference on the same frame before either physical path.
    // The local reference bypasses the music delay, so the measured gap is absolute.
    @inline(__always) func send(_ l: Float, _ r: Float, _ x: Float, _ y: Float) -> Float {
        var reference: Float = 0
        if cursor < train.count { reference = train[cursor]; cursor += 1 }
        if musicGain < target { musicGain = min(target,musicGain+fadeStep) }
        else if musicGain > target { musicGain = max(target,musicGain-fadeStep) }
        as_push(queue, (l+x)*musicGain + reference, (r+y)*musicGain + reference)
        return reference
    }
}

// Feed and service AVFoundation on the same serial queue, independently of menu tracking.
final class DirectPlayer {
    let player = AVPlayer()
    private let worker = DispatchQueue(label:"AirSync.playback", qos:.userInitiated)
    private let monitor = DispatchQueue(label:"AirSync.monitor")
    // Apart from the monitor, whose player queries can block while a stream is stuck.
    private let transport = DispatchQueue(label:"AirSync.transport")
    private var watch = StallWatch(now:0)
    private var keeper = QueueKeeper()
    private var skip = 0      // input frames still to drop
    private var stallObserver: NSObjectProtocol?
    private var checking = false
    private var retryInFlight = false
    private var currentItem: AVPlayerItem?
    private var lastFeed = 0.0
    private var fraction = 0.0
    private var peak = 0
    private(set) var sampleTime = 0.0
    private(set) var outputPeak = 0
    // Keep the entire UI interval. A quiet final 320 ms must not hide a
    // signal that arrived earlier in the same interval.
    private var intervalPeak = 0
    func takeOutputPeak() -> Int {
        defer { intervalPeak = 0 }
        return intervalPeak
    }
    private(set) var correcting = false
    private(set) var deviceUID: String?
    private var stream: Stream?
    private var timer: DispatchSourceTimer?
    private var pcm = [UInt8](repeating:0,count:16384*6)
    private(set) var depth: PCMDepth = .standard
    private var lastPoll = 0.0
    private var bass = ASBass()
    private var bassDB: Float = 0
    func setBass(_ db:Double) {
        worker.async { self.bassDB = Float(db) }
    }
    private var currentMix: DirectMix?
    private(set) var epoch = UUID()
    private var idle = InputGap()
    var onStall: (() -> Void)?
    private(set) var rate = 0
    private(set) var bufferedMS = 0
    private(set) var playing = false
    var mix: DirectMix? {
        didSet {
            intervalPeak = 0
            let next = mix
            worker.async { self.currentMix = next; self.bass = ASBass(); self.peak = 0; self.idle = InputGap() }
        }
    }
    var onFailure: ((String) -> Void)?

    // AirPlay can suspend the playhead while negotiating. Keep feeding real-time
    // silence during that interval, bounded by the playback watchdog.
    static func padding(rate:Int, elapsed:Double, fraction:inout Double) -> Int {
        let n = max(0,min(0.05,elapsed))*Double(rate) + fraction
        fraction = n - floor(n)
        return Int(n)
    }

    func resetStream() {
        guard rate > 0 else { return }
        let hz = rate, format = depth
        epoch = UUID()
        let token = epoch
        playing = false
        sampleTime = 0
        outputPeak = 0; intervalPeak = 0; correcting = false
        bufferedMS = 0
        worker.async {
            self.timer?.cancel()
            self.stream?.close()
            self.start(hz,format,token)
        }
    }

    func prepare(_ hz: Int, depth format: PCMDepth = .standard) {
        if rate == hz && depth == format { return }
        stop()
        rate = hz
        depth = format
        let token = epoch
        worker.async { self.start(hz,format,token) }
    }
    private func start(_ hz:Int,_ format:PCMDepth,_ token:UUID) {
        bass = ASBass()
        let s = Stream(rate:hz,depth:format,queue:worker)
        stream = s
        s.writePCM(nil,count:Int(Double(hz)*QueueKeeper.prefill)*format.frameBytes)
        let item = AVPlayerItem(asset:s.asset)
        currentItem = item
        retryInFlight = false
        checking = false
        peak = 0
        fraction = 0
        item.preferredForwardBufferDuration = QueueKeeper.readAhead
        player.allowsExternalPlayback = true
        player.automaticallyWaitsToMinimizeStalling = false
        player.replaceCurrentItem(with:item)
        player.playImmediately(atRate:1)
        lastPoll = 0
        lastFeed = ProcessInfo.processInfo.systemUptime
        watch = StallWatch(now:lastFeed)
        keeper = QueueKeeper()
        skip = 0
        idle = InputGap()
        observeStalls(item)
        let t = DispatchSource.makeTimerSource(queue:worker)
        timer = t
        t.schedule(deadline:.now(),repeating:.milliseconds(32),leeway:.milliseconds(4))
        t.setEventHandler { [weak self] in self?.feed(token) }
        t.resume()
    }

    private func observeStalls(_ item:AVPlayerItem?) {
        if let stallObserver { NotificationCenter.default.removeObserver(stallObserver) }
        stallObserver = item.map { item in
            NotificationCenter.default.addObserver(forName:AVPlayerItem.playbackStalledNotification,object:item,queue:nil) { [weak self] _ in
                guard let self else { return }
                self.worker.async {
                    guard self.currentItem === item else { return }
                    streamLog.notice("player stalled at \(self.watch.position, format:.fixed(precision:2)) s")
                    self.watch.reportStall(now:ProcessInfo.processInfo.systemUptime,confirmed:true)
                    self.keeper.reset()
                    self.push(item)
                }
            }
        }
    }

    /// Worker queue. Restart a halted player, or ask for a new stream. False when giving up on this one.
    @discardableResult private func push(_ item:AVPlayerItem) -> Bool {
        let action = watch.step(now:ProcessInfo.processInfo.systemUptime)
        switch action {
        case .none: return true
        case .restart: return false
        case .resume, .kick:
            // AVPlayer can block for seconds during a route stall. Do not
            // queue more pause/play commands behind a blocked one.
            guard !retryInFlight else { return true }
            retryInFlight = true
            streamLog.notice("resuming player, \(action == .kick ? "pause and play" : "play", privacy:.public)")
            transport.async {
                defer {
                    self.worker.async {
                        if self.currentItem === item { self.retryInFlight = false }
                    }
                }
                guard self.player.currentItem === item else { return }
                if action == .kick { self.player.pause() }
                self.player.playImmediately(atRate:1)
            }
            return true
        }
    }

    /// Worker queue. Write frames, minus those the queue keeper wants dropped.
    private func write(_ s:Stream,_ source:UnsafeRawPointer?,_ frames:Int) {
        let drop = min(skip,frames)
        skip -= drop
        guard frames > drop else { return }
        s.writePCM(source.map { $0+drop*s.depth.frameBytes },count:(frames-drop)*s.depth.frameBytes)
    }

    private func fail(_ message:String,_ token:UUID) {
        timer?.cancel()
        DispatchQueue.main.async { [weak self] in
            guard let self, self.epoch == token else { return }
            self.onFailure?(message)
        }
    }
    private func feed(_ token:UUID) {
        guard let s = stream, let item = currentItem else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let elapsed = now-lastFeed
        lastFeed = now
        if let m = currentMix {
            if as_drops(m.queue) > 0 { fail("Audio overrun. Reconnect AirPlay.",token); return }
            var batchPeak: UInt32 = 0
            let n = Int(as_encode_eq(m.queue,&pcm,16384,Int32(s.depth.rawValue),&batchPeak,&bass,Int32(s.rate),bassDB))
            let pad = idle.padding(received:n, elapsed:elapsed, rate:s.rate)
            if pad > 0 { bass = ASBass(); write(s,nil,pad) }
            if n>0 {
                peak = max(peak,Int(batchPeak))
                pcm.withUnsafeBytes { write(s,$0.baseAddress,n) }
            }
        } else {
            idle = InputGap()
            let n = Self.padding(rate:s.rate,elapsed:elapsed,fraction:&fraction)
            if n>0 { write(s,nil,n) }
        }
        guard now-lastPoll >= 0.32 else { return }
        lastPoll = now
        if s.lost > 0 { fail("AirPlay interrupted. Reconnect.",token); return }
        if s.end >= s.size-s.bytesPerSecond {
            timer?.cancel()
            s.close()
            start(s.rate,s.depth,token)
            return
        }
        if !push(item) {
            streamLog.notice("rebuilding stream")
            timer?.cancel()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.epoch == token else { return }
                if let recover = self.onStall { recover() }
                else { self.onFailure?("Playback stalled.") }
            }
            return
        }
        guard !checking else { return }
        checking = true
        // Never block the WAV loader or PCM consumer on an AVPlayer query.
        monitor.async {
            let time = item.currentTime().seconds
            let sampled = ProcessInfo.processInfo.systemUptime
            let uid = self.player.audioOutputDeviceUniqueID
            let failed = item.status == .failed || self.player.status == .failed
            let message = item.error?.localizedDescription
            let active = self.player.timeControlStatus == .playing
            let halted = self.player.rate == 0 && item.status == .readyToPlay && self.player.currentItem === item
            self.worker.async {
                guard self.currentItem === item else { return }
                self.checking = false
                if failed { self.fail(message ?? "AirPlay interrupted. Reconnect.",token); return }
                if halted {
                    self.watch.reportStall(now:sampled,confirmed:false)
                    // Resume as soon as the monitor sees rate zero, without
                    // waiting for another feed poll or the late notification.
                    self.push(item)
                }
                let moving = self.watch.observe(time,sampled:sampled)
                let queue = Double(s.end-44)/Double(s.bytesPerSecond)-self.watch.position
                let ms = Int(max(0,queue)*1000)
                // A late answer would misread the queue by the time it took.
                let fresh = ProcessInfo.processInfo.systemUptime-sampled < 0.1
                if self.skip == 0, fresh {
                    let fix = self.keeper.correction(queue:queue,moving:moving)
                    if fix != 0 { streamLog.notice("queue \(ms) ms, correcting by \(Int(fix*1000)) ms") }
                    if fix > 0 { s.writePCM(nil,count:Int(fix*Double(s.rate))*s.depth.frameBytes) }
                    if fix < 0 { self.skip = Int(-fix*Double(s.rate)) }
                }
                let draining = self.skip > 0
                let level = self.peak
                self.peak = 0
                DispatchQueue.main.async {
                    guard self.epoch == token else { return }
                    self.bufferedMS = ms
                    self.sampleTime = sampled
                    self.deviceUID = uid
                    self.correcting = draining
                    self.intervalPeak = max(self.intervalPeak,level)
                    self.outputPeak = level
                    self.playing = active
                }
            }
        }
    }

    func stop() {
        epoch = UUID()
        mix = nil
        deviceUID = nil; intervalPeak = 0; correcting = false
        outputPeak = 0; rate = 0; playing = false; bufferedMS = 0
        worker.async {
            self.observeStalls(nil)
            self.currentItem = nil
            self.timer?.cancel(); self.timer = nil
            self.stream?.close(); self.stream = nil
            self.player.pause(); self.player.replaceCurrentItem(with:nil)
        }
    }
}

// A queue estimate is a starting point, never an acoustic measurement.
struct QueueEstimate {
    private var samples = [Int]()
    private(set) var stable: Int?
    mutating func observe(_ ms: Int, valid: Bool) {
        guard valid, (1200...5800).contains(ms) else {
            samples.removeAll()
            stable = nil
            return
        }
        samples.append(ms)
        if samples.count > 3 { samples.removeFirst() }
        stable = samples.count == 3 && samples.max()! - samples.min()! <= 45 ? samples.sorted()[1] : nil
    }
    func correction(current:Double, initial:Bool, trim:Double) -> Double? {
        guard let value = target(trim:trim), initial || abs(value-current) >= 80 else { return nil }
        return value
    }
    func target(trim: Double) -> Double? {
        guard let stable else { return nil }
        let value = Double(stable) + trim
        return (0...5800).contains(value) ? value : nil
    }
}


// Sample at one second intervals. QueueKeeper drains a long queue by itself, for example
// after choosing a speaker. Step in only when it cannot. Never restart in a loop.
struct QueueGuard {
    enum Action { case wait, restart, disconnect }
    private var excessive = 0
    private var lastRestart = -Double.infinity
    mutating func observe(ms:Int, now:Double, fresh:Bool) -> Action {
        guard fresh, ms > 5800 else { excessive = 0; return .wait }
        excessive += 1
        guard excessive >= 8 else { return .wait }
        excessive = 0
        guard now-lastRestart >= 60 else { return .disconnect }
        lastRestart = now
        return .restart
    }
}

// A render callback can skip a timer tick. Wait for a sustained gap before
// filling it, then pace silence until real samples resume.
struct InputGap {
    private var pending = 0.0
    private var filling = false
    mutating func padding(received:Int, elapsed:Double, rate:Int) -> Int {
        if received > 0 { pending = 0; filling = false; return 0 }
        pending += min(0.05,max(0,elapsed))*Double(rate)
        guard filling || pending >= Double(rate)*0.10 else { return 0 }
        filling = true
        let n = Int(pending)
        pending -= Double(n)
        return n
    }
}
