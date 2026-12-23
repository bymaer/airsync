import AVKit
import SwiftUI
import CoreAudio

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
    private var checking = false
    private var currentItem: AVPlayerItem?
    private var lastFeed = 0.0
    private var fraction = 0.0
    private var peak = 0
    private(set) var sampleTime = 0.0
    private(set) var outputPeak = 0
    private var stream: Stream?
    private var timer: DispatchSourceTimer?
    private var pcm = [UInt8](repeating:0,count:16384*6)
    private(set) var depth: PCMDepth = .standard
    private var lastProgress = 0.0
    private var position = 0.0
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
            let next = mix
            worker.async { self.currentMix = next; self.bass = ASBass() }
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
        outputPeak = 0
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
        s.writePCM(nil,count:(hz/2)*format.frameBytes)
        let item = AVPlayerItem(asset:s.asset)
        currentItem = item
        checking = false
        peak = 0
        fraction = 0
        item.preferredForwardBufferDuration = 0.5
        player.allowsExternalPlayback = true
        player.automaticallyWaitsToMinimizeStalling = false
        player.replaceCurrentItem(with:item)
        player.playImmediately(atRate:1)
        position = 0
        lastPoll = 0
        lastProgress = ProcessInfo.processInfo.systemUptime
        idle = InputGap()
        lastFeed = lastProgress
        let t = DispatchSource.makeTimerSource(queue:worker)
        timer = t
        t.schedule(deadline:.now(),repeating:.milliseconds(32),leeway:.milliseconds(4))
        t.setEventHandler { [weak self] in self?.feed(token) }
        t.resume()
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
            if pad > 0 { bass = ASBass(); s.writePCM(nil,count:s.depth.frameBytes*pad) }
            if n>0 {
                peak = max(peak,Int(batchPeak))
                pcm.withUnsafeBytes { s.writePCM($0.baseAddress, count:s.depth.frameBytes*n) }
            }
        } else {
            idle = InputGap()
            let n = Self.padding(rate:s.rate,elapsed:elapsed,fraction:&fraction)
            if n>0 { s.writePCM(nil,count:n*s.depth.frameBytes) }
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
        if now-lastProgress > 8 {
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
            let failed = item.status == .failed || self.player.status == .failed
            let message = item.error?.localizedDescription
            let active = self.player.timeControlStatus == .playing
            if self.player.rate == 0 && item.status == .readyToPlay && self.player.currentItem === item {
                self.player.playImmediately(atRate:1)
            }
            self.worker.async {
                guard self.currentItem === item else { return }
                self.checking = false
                if failed { self.fail(message ?? "AirPlay interrupted. Reconnect.",token); return }
                if time.isFinite && time > self.position {
                    self.position = time
                    self.lastProgress = sampled
                }
                let ms = Int(max(0,Double(s.end-44)/Double(s.bytesPerSecond)-self.position)*1000)
                let level = self.peak
                self.peak = 0
                DispatchQueue.main.async {
                    guard self.epoch == token else { return }
                    self.bufferedMS = ms
                    self.sampleTime = sampled
                    self.outputPeak = level
                    self.playing = active
                }
            }
        }
    }

    func stop() {
        epoch = UUID()
        mix = nil
        outputPeak = 0; rate = 0; playing = false; bufferedMS = 0
        worker.async {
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


// Sample at one second intervals. Ignore brief handoffs. Never restart in a loop.
struct QueueGuard {
    enum Action { case wait, restart, disconnect }
    private var excessive = 0
    private var lastRestart = -Double.infinity
    mutating func observe(ms:Int, now:Double, fresh:Bool) -> Action {
        guard fresh, ms > 5800 else { excessive = 0; return .wait }
        excessive += 1
        guard excessive >= 3 else { return .wait }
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
struct StallRecovery {
    private var last = -Double.infinity
    mutating func canRetry(now:Double) -> Bool {
        guard now-last >= 60 else { return false }
        last = now
        return true
    }
}
