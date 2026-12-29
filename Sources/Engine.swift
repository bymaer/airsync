import Foundation
import CoreAudio
import AudioToolbox
import OSLog

private let captureLog = Logger(subsystem:"io.github.bymaer.airsync", category:"capture")

// MARK: - Real-time pieces

/// Stereo delay line used on the IO thread. `delayFrames` and the level peak are shared
/// with the main thread through relaxed atomics (Atomics.h); everything else is IO-only.
final class DelayLine {
    let capacity: Int
    private let buf: UnsafeMutablePointer<Float>   // stereo interleaved
    private var writePos = 0
    private var cycleDelay = 0                       // delay read once per IO cycle
    private var cyclePeak: Float = 0
    private let shared = UnsafeMutablePointer<Int64>.allocate(capacity: 1)
    private let peakBox = UnsafeMutablePointer<Float>.allocate(capacity: 1)

    init(seconds: Double, sampleRate: Double) {
        capacity = Int(seconds * sampleRate) + 1
        buf = .allocate(capacity: capacity * 2)
        buf.initialize(repeating: 0, count: capacity * 2)
        shared.initialize(to: 0)
        peakBox.initialize(to: 0)
    }
    deinit { buf.deallocate(); shared.deallocate(); peakBox.deallocate() }

    /// Main thread.
    var delayFrames: Int {
        get { Int(as_load64(shared)) }
        set { as_store64(shared, Int64(min(max(newValue, 0), capacity - 1))) }
    }
    /// Main thread: highest level since the last call.
    func takePeak() -> Float { as_exchangef(peakBox, 0) }

    /// IO thread, once per cycle around `process` calls.
    @inline(__always) func beginCycle() { cycleDelay = Int(as_load64(shared)); cyclePeak = 0 }
    @inline(__always) func endCycle() { if cyclePeak > as_loadf(peakBox) { as_storef(peakBox, cyclePeak) } }

    @inline(__always) func process(_ inL: Float, _ inR: Float) -> (Float, Float) {
        let w = writePos
        buf[w * 2] = inL; buf[w * 2 + 1] = inR
        let a = max(abs(inL), abs(inR)); if a > cyclePeak { cyclePeak = a }
        var r = w - cycleDelay
        if r < 0 { r += capacity }
        writePos = w + 1 == capacity ? 0 : w + 1
        return (buf[r * 2], buf[r * 2 + 1])
    }
}

/// Everything the IO callback touches for one aggregate device: no allocation, no locks and
/// no Swift arrays on the IO thread.
///
/// The delay lines are created fresh with every device. Measurements showed that audio
/// already inside a delay line loses its timing (by 0.4–0.5 s, not reproducibly) when the
/// taps are recreated, so after a rebuild the Mac copy starts empty and is exact again
/// once it has refilled (~2 s). Rebuilds are therefore kept rare.
final class Renderer {
    var directMix: DirectMix?
    static let maxIn = 6, maxOut = 16
    let mirror: DelayLine      // mirrored apps (Spotify by default)
    let probe: DelayLine?      // calibration chirps (closed loop)
    let others: DelayLine?     // every other app
    private let inPtr = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: maxIn)
    private let inStride = UnsafeMutablePointer<Int>.allocate(capacity: maxIn)
    private let outPtr = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: maxOut)
    private let outStride = UnsafeMutablePointer<Int>.allocate(capacity: maxOut)

    init(sampleRate: Double, probe: Bool, others: Bool) {
        mirror = DelayLine(seconds: 6, sampleRate: sampleRate)
        self.probe = probe ? DelayLine(seconds: 6, sampleRate: sampleRate) : nil
        self.others = others ? DelayLine(seconds: 6, sampleRate: sampleRate) : nil
    }
    deinit { inPtr.deallocate(); inStride.deallocate(); outPtr.deallocate(); outStride.deallocate() }

    /// Input channels, in tap order: mirrored L R, [probe L R], [others L R]. Float32, any layout.
    func render(_ inData: UnsafePointer<AudioBufferList>, _ outData: UnsafeMutablePointer<AudioBufferList>) {
        let inList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inData))
        let outList = UnsafeMutableAudioBufferListPointer(outData)

        var nIn = 0, inFrames = Int.max
        for b in inList {
            guard let p = b.mData?.assumingMemoryBound(to: Float.self), b.mNumberChannels > 0 else { continue }
            let ch = Int(b.mNumberChannels)
            inFrames = min(inFrames, Int(b.mDataByteSize) / (4 * ch))
            for c in 0..<ch where nIn < Renderer.maxIn { inPtr[nIn] = p + c; inStride[nIn] = ch; nIn += 1 }
        }
        var nOut = 0, outFrames = Int.max
        for b in outList {
            guard let p = b.mData?.assumingMemoryBound(to: Float.self), b.mNumberChannels > 0 else { continue }
            let ch = Int(b.mNumberChannels)
            outFrames = min(outFrames, Int(b.mDataByteSize) / (4 * ch))
            for c in 0..<ch where nOut < Renderer.maxOut { outPtr[nOut] = p + c; outStride[nOut] = ch; nOut += 1 }
        }
        guard nOut > 0 else { return }
        let n = nIn == 0 ? outFrames : min(inFrames, outFrames)
        @inline(__always) func sample(_ c: Int, _ i: Int) -> Float { c < nIn ? inPtr[c][i * inStride[c]] : 0 }

        let othersBase = probe == nil ? 2 : 4
        directMix?.begin()
        mirror.beginCycle(); probe?.beginCycle(); others?.beginCycle()
        defer { mirror.endCycle(); probe?.endCycle(); others?.endCycle() }
        for i in 0..<n {
            let l = sample(0, i)
            let r = nIn > 1 ? sample(1, i) : l
            var (ol, or) = mirror.process(l, r)
            if let mix = directMix {
                let ping = mix.send(l, r, mix.hasSecond ? sample(2,i) : 0, mix.hasSecond ? sample(3,i) : 0)
                ol = (mix.includeLocal ? ol * mix.musicGain : 0) + ping
                or = (mix.includeLocal ? or * mix.musicGain : 0) + ping
            }
            if let probe {
                let (pl, pr) = probe.process(sample(2, i), sample(3, i))
                ol += pl; or += pr
            }
            if let others {
                let (xl, xr) = others.process(sample(othersBase, i), sample(othersBase + 1, i))
                ol += xl; or += xr
            }
            for k in 0..<nOut { outPtr[k][i * outStride[k]] = (k & 1 == 0) ? ol : or }
        }
        // Frames we had no input for (shouldn't happen) are silenced.
        if n < outFrames {
            for k in 0..<nOut { for i in n..<outFrames { outPtr[k][i * outStride[k]] = 0 } }
        }
    }
}

// MARK: - Engine

final class Engine: ObservableObject {
    private let defaults = UserDefaults.standard

    let bridge = DirectPlayer()
    @Published var bassDB = min(6.0,max(0.0,UserDefaults.standard.double(forKey:"airBassDB"))) {
        didSet {
            defaults.set(bassDB,forKey:"airBassDB")
            bridge.setBass(bassDB)
        }
    }
    @Published var pcmDepth: PCMDepth = .saved(.standard) {
        didSet { defaults.set(pcmDepth.rawValue,forKey:"airPCMDepth") }
    }
    var formatLabel: String {
        let hz = bridge.rate
        let frequency = hz % 1000 == 0 ? String(hz/1000) : String(format:"%.1f", Double(hz)/1000)
        return "PCM \(bridge.depth.rawValue)-bit · \(frequency) kHz"
    }
    private var profiles: DelayProfiles { DelayProfiles(defaults: defaults) }
    @Published var reconnecting = false
    private var switchID = UUID()
    private var estimate = QueueEstimate()
    private var autoPending = false
    private var queueGuard = QueueGuard()
    private var stallRecovery = StallRecovery()
    private var signalMonitor = SignalMonitor()
    private let captureLane = CaptureLane()
    private var accessHint: DispatchWorkItem?
    private var systemCapture: CaptureDevice?
    private var lastAppScan = -Double.infinity
    private var speakerID: AudioObjectID?
    private var lastSpeakerEdit = Date.distantPast
    private var speakerWork: DispatchWorkItem?
    @Published var estimated = false
    @Published var autoDelay: Bool {
        didSet {
            defaults.set(autoDelay,forKey:"autoDelay")
            resetEstimate()
            if !autoDelay && direct { loadDelay() }
        }
    }
    private func resetEstimate() {
        estimate = QueueEstimate()
        autoPending = autoDelay
        estimated = false
    }
    private func observeDelay(peak: Int) {
        guard !calibrating, !localOnly else { return }
        estimate.observe(bufferMS, valid: bridge.playing && !bridge.correcting && peak > 0 &&
            ProcessInfo.processInfo.systemUptime - bridge.sampleTime < 0.7)
        guard autoDelay, autoPending || estimated, estimate.stable != nil,
              let value = estimate.correction(current:delayMs, initial:autoPending, trim:profiles.trim(loadedUID,receiver)) else { return }
        autoPending = false
        restoring = true
        delayMs = value
        restoring = false
        estimated = true
    }

    // Keep the receiver's player alive when both local devices use the same rate.
    // Wait for Core Audio to publish a usable device before recreating the tap.
    private func followOutput() {
        guard direct, enabled, !reconnecting else { return }
        let resume = sending
        reconnecting = true
        let token = UUID()
        switchID = token
        teardown()
        resetEstimate()
        bufferMS = 0
        level = 0
        status = "Ready"
        func settle(_ previous:String, _ attempts:Int) {
            DispatchQueue.main.asyncAfter(deadline:.now()+0.3) { [weak self] in
                guard let self, self.enabled, self.direct, self.switchID == token else { return }
                let id = systemOutput()
                let uid = self.localUID
                let hz = caGet(id,kAudioDevicePropertyNominalSampleRate,Double(0))
                guard id != 0, !uid.isEmpty, uid == previous, (8000...192000).contains(hz), !defaultOutputIsAirPlay() else {
                    if attempts > 0 { settle(uid,attempts-1) }
                    else { self.failDirect("Choose a local Mac output, then turn AirSync on.") }
                    return
                }
                self.reconnecting = false
                self.prepareDirect()
                guard resume, self.enabled else { return }
                self.build()
            }
        }
        settle(localUID,9)
    }

    private var activeUID = ""
    private var loadedUID = ""
    var localUID: String { direct ? caString(systemOutput(), kAudioDevicePropertyDeviceUID) : deviceUID }
    var receiver: String { profile.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Default" : profile.trimmingCharacters(in: .whitespacesAndNewlines) }
    @Published var profile: String {
        didSet { defaults.set(profile, forKey:"directProfile"); if direct { loadDelay() } }
    }
    private var restoring = false
    @Published var direct: Bool {
        didSet {
            guard direct != oldValue else { return }
            enabled = false
            status = "Off"
            defaults.set(direct, forKey:"directMode")
            routing = Routing(defaults, direct:direct)
            mirrorAll = defaults.bool(forKey:direct ? "directAll" : "mirrorAll")
            loadDelay()
            refreshVolumes()
        }
    }
    @Published private(set) var directState = DirectState.idle
    var sending: Bool { directState != .idle }
    private var volumeDevice: AudioObjectID?
    private let volumeQueue = DispatchQueue(label:"AirSync.volume")
    private var volumeWork: DispatchWorkItem?
    private var lastVolumeEdit = Date.distantPast
    private(set) var bufferMS = 0
    func loadDelay() {
        resetEstimate()
        restoring = true
        loadedUID = localUID
        delayMs = direct ? profiles.value(loadedUID,receiver) : (defaults.object(forKey:"delayMs") as? Double ?? 1942)
        restoring = false
    }
    func toggleSend() {
        guard direct, enabled, !calibrating, !reconnecting else { return }
        if sending {
            enabled = false
        } else {
            guard bridge.rate > 0 else { prepareDirect(); return }
            resetEstimate()
            build()
        }
    }
    func retryCapture() {
        guard enabled, direct, !calibrating, !reconnecting, directState == .noSignal else { return }
        rebuild()
    }

    private func failDirect(_ reason: String) {
        enabled = false
        status = reason
    }
    private func prepareDirect() {
        let id = systemOutput()
        guard id != 0, !defaultOutputIsAirPlay(), !localUID.isEmpty else {
            failDirect("Choose headphones or speakers as Mac output."); return
        }
        let hz = caGet(id,kAudioDevicePropertyNominalSampleRate,Double(0))
        guard (8000...192000).contains(hz) else { failDirect("Local output unavailable"); return }
        activeUID = localUID
        refreshVolumes(); loadDelay()
        bridge.onFailure = { [weak self] reason in self?.failDirect(reason) }
        bridge.onStall = { [weak self] in
            guard let self, self.enabled, self.direct else { return }
            guard self.stallRecovery.canRetry(now:ProcessInfo.processInfo.systemUptime) else {
                self.failDirect("AirPlay keeps stalling. Check the speaker and reconnect.")
                return
            }
            self.recoverPlayer()
        }
        bridge.setBass(bassDB)
        bridge.prepare(Int(hz),depth:pcmDepth)
        status = "Ready"
    }
    @Published var enabled = false { didSet { if enabled != oldValue { enabled ? start() : stop() } } }
    @Published var delayMs: Double {
        didSet {
            if !restoring {
                if direct {
                    autoPending = false
                    estimated = false
                    profiles.save(delayMs,loadedUID,receiver)
                    if sending, autoDelay, let base = estimate.stable {
                        profiles.saveTrim(delayMs-Double(base),loadedUID,receiver)
                    }
                }
                else { defaults.set(delayMs, forKey:"delayMs") }
            }
            if !calibrating && status.hasPrefix("In sync") { status = "Ready" }
            applyParams()
        }
    }
    /// Temporarily bypass all saved rules.
    @Published var mirrorAll: Bool {
        didSet { defaults.set(mirrorAll, forKey: direct ? "directAll" : "mirrorAll"); rebuild() }
    }
    @Published var routing: Routing {
        didSet {
            routing.save(defaults, direct:direct)
            if !mirrorAll && !routing.sameOutputs(as:oldValue) { rebuild() }
        }
    }
    var effective: Routing {
        var result = routing
        if mirrorAll { result.fallback = .both; result.overrides = [:] }
        return result
    }
    @Published var apps: [AudioApp] = []
    @Published var localName = "Mac"
    @Published var remoteName = "AirPlay"
    @Published var hasLocalVolume = false
    @Published var airSelected = false
    private(set) var localOnly = false
    /// Delay other apps by the latency AirPlay reports, so video players stay lip-synced.
    /// Off = no delay (games, calls), but video sound will run ahead of the picture.
    @Published var othersSync: Bool {
        didSet { defaults.set(othersSync, forKey: "othersSync"); applyParams() }
    }
    @Published var deviceUID: String {
        didSet { defaults.set(deviceUID, forKey: "deviceUID"); rebuild() }
    }
    @Published var status = "Off"
    @Published var level: Float = 0
    @Published var devices: [OutputDevice] = outputDevices()
    @Published var macVolume: Double = 0
    @Published var homeVolume: Double = 0
    @Published var hasAirPlay = false
    @Published var calibrating = false

    /// Approximate Mac speaker latency, used only for the lip-sync delay of other apps.
    let macLatency = 0.1
    /// Release the audio device after this long without mirrored output, so the Mac can sleep.
    let idleAfter: TimeInterval = 30

    private(set) var renderer: Renderer?
    private(set) var sampleRate: Double = 48000
    private var tappedKey = ""
    /// Helper bundle ID → app bundle ID, remembered so a bundle-ID tap covers helpers too.
    private var helperApps: [String: String]
    private var watchTimer: Timer?
    private var silentSince: Date?
    private var outputListener: AudioObjectPropertyListenerBlock?
    /// Calibration: extra process whose audio goes through its own delay line.
    private(set) var probeProcess: AudioObjectID?
    var probeDelayMs: Double = 0 { didSet { applyParams() } }
    let log = CommandLine.arguments.contains("--log")
    /// macOS 26 taps can follow bundle IDs, so apps' process churn needs no re-tapping.
    private var tapsByBundle: Bool {
        #if compiler(>=6.2)   // macOS 26 SDK
        if #available(macOS 26.0, *) { return true }
        #endif
        return false
    }

    init() {
        let mode = defaults.object(forKey:"directMode") as? Bool ?? true
        autoDelay = defaults.object(forKey:"autoDelay") as? Bool ?? true
        direct = mode
        profile = defaults.string(forKey:"directProfile") ?? ""
        delayMs = defaults.object(forKey: "delayMs") as? Double ?? 1942
        mirrorAll = defaults.bool(forKey: mode ? "directAll" : "mirrorAll")
        routing = Routing(defaults, direct:mode)
        helperApps = defaults.dictionary(forKey: "helperApps") as? [String: String] ?? [:]
        othersSync = defaults.object(forKey: "othersSync") as? Bool ?? true
        deviceUID = defaults.string(forKey: "deviceUID") ?? "BuiltInSpeakerDevice"
        loadDelay()
    }

    func debug(_ s: String) {
        guard log else { return }
        let t = String(format: "%.3f", Date().timeIntervalSince1970)
        FileHandle.standardError.write("[\(t)] \(s)\n".data(using: .utf8)!)
    }

    // MARK: Volumes

    func refreshVolumes() {
        if direct && !enabled && loadedUID != localUID { loadDelay() }
        let local = direct ? systemOutput() : deviceID(uid: deviceUID)
        if volumeDevice != local {
            volumeWork?.cancel()
            volumeWork = nil
            lastVolumeEdit = .distantPast
            volumeDevice = local
        }
        let volume = getVolume(local)
        if hasLocalVolume != (volume != nil) { hasLocalVolume = volume != nil }
        let name = local.map { caString($0, kAudioObjectPropertyName) } ?? "Output unavailable"
        if localName != name { localName = name }
        if Date().timeIntervalSince(lastVolumeEdit) > 0.6 && macVolume != (volume ?? 0) { macVolume = volume ?? 0 }
        let selected = defaultOutputIsAirPlay()
        if airSelected != selected { airSelected = selected }
        let air = direct ? (enabled ? playerSpeaker(bridge.deviceUID) : nil) : (selected ? systemOutput() : nil)
        if speakerID != air {
            speakerWork?.cancel()
            speakerWork = nil
            speakerID = air
            lastSpeakerEdit = .distantPast
        }
        let speakerName = air.map { caString($0, kAudioObjectPropertyName) } ?? "AirPlay"
        if remoteName != speakerName { remoteName = speakerName }
        let hp = getVolume(air)
        if hasAirPlay != (hp != nil) { hasAirPlay = hp != nil }
        if Date().timeIntervalSince(lastSpeakerEdit)>0.6 && homeVolume != (hp ?? 0) { homeVolume = hp ?? 0 }
    }
    func setSpeakerVolume(_ value:Double) {
        guard direct, enabled, let id = speakerID else { return }
        lastSpeakerEdit = Date()
        homeVolume = value
        guard speakerWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.speakerWork = nil
            guard self.enabled, self.direct, self.speakerID == id else { return }
            let v = self.homeVolume
            let player = self.bridge.player
            self.volumeQueue.async {
                if playerSpeaker(player.audioOutputDeviceUniqueID) == id { setVolume(id,v) }
            }
        }
        speakerWork = work
        DispatchQueue.main.asyncAfter(deadline:.now()+0.04,execute:work)
    }
    func setMacVolume(_ v: Double) {
        guard let id = volumeDevice else { return }
        macVolume = v
        lastVolumeEdit = Date()
        guard volumeWork == nil else { return }
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.volumeWork = nil
            guard self.volumeDevice == id else { return }
            let value = self.macVolume
            self.volumeQueue.async { setVolume(id,value) }
        }
        volumeWork = work
        DispatchQueue.main.asyncAfter(deadline:.now()+0.025,execute:work)
    }
    func setHomeVolume(_ v: Double) { homeVolume = v; if defaultOutputIsAirPlay() { setVolume(caGet(systemObject, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0)), v) } }

    // MARK: Lifecycle

    private func applyParams() {
        guard let r = renderer else { return }
        r.probe?.delayFrames = Int((probeDelayMs / 1000 * sampleRate).rounded())
        if direct {
            r.mirror.delayFrames = Int((delayMs / 1000 * sampleRate).rounded())
            return
        }
        let others = othersSync ? max(0, (airplayReportedLatency() ?? 0) - macLatency) : 0
        r.mirror.delayFrames = Int(((localOnly ? others : delayMs / 1000) * sampleRate).rounded())
        r.others?.delayFrames = Int((others * sampleRate).rounded())
    }

    func rebuild() {
        guard enabled else { return }
        if direct && !sending { return }
        debug("rebuild")
        teardown(); build()
    }

    private func start() {
        if log {
            for p in audioProcesses() {
                debug("audio process pid=\(p.pid) bundle=\(p.bundleID) app=\(p.appID) playing=\(p.playing)")
            }
        }
        devices = outputDevices()
        silentSince = nil
        watchTimer?.invalidate()
        watchTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.tick()
        }
        // The AirPlay device only exists while it is the system output: follow changes.
        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self, self.enabled else { return }
            if self.direct {
                if self.activeUID != self.localUID { self.followOutput() }
                return
            }
            guard !self.calibrating else { return }
            self.debug("default output changed")
            self.rebuild()
        }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(systemObject, &addr, .main, block)
        outputListener = block
        if direct { prepareDirect() } else { build() }
    }

    private func recoverPlayer() {
        bridge.mix?.cancelPing()
        bridge.mix?.setDucking(false)
        resetEstimate()
        bufferMS = 0
        if sending && !directState.startingCapture { directState = .recovering }
        bridge.resetStream()
    }

    private func tick() {
        guard enabled else { return }
        if direct {
            guard !reconnecting, !directState.startingCapture else { return }
            let hz = caGet(systemOutput(), kAudioDevicePropertyNominalSampleRate, Double(0))
            guard activeUID == localUID, !defaultOutputIsAirPlay(), (8000...192000).contains(hz),
                  Int(hz) == bridge.rate else { followOutput(); return }
            let now = ProcessInfo.processInfo.systemUptime
            if bufferMS != bridge.bufferedMS { bufferMS = bridge.bufferedMS }
            switch queueGuard.observe(ms:bufferMS,now:now,fresh:renderer != nil && !calibrating && now-bridge.sampleTime < 0.8) {
            case .restart:
                recoverPlayer()
                return
            case .disconnect:
                failDirect("AirPlay is too far behind. Reconnect the speaker.")
                return
            case .wait: break
            }
            if let renderer { checkDirect(renderer, now:now) }
            return
        }
        level = renderer?.mirror.takePeak() ?? 0
        debug("status=\(status) level=\(level)")
        guard !calibrating else { return }

        let procs = audioProcesses()
        learnHelpers(procs)
        let rules = effective
        let playing = procs.contains { $0.playing && rules.route($0.appID) != .remote }
        if renderer == nil && !playing { return }
        if renderer == nil {
            // Idle or waiting: come back as soon as a mirrored app plays (and AirPlay is selected).
            if defaultOutputIsAirPlay() { build() }
            return
        }
        if playing { silentSince = nil }
        else if silentSince == nil { silentSince = Date() }
        else if Date().timeIntervalSince(silentSince!) > idleAfter {
            debug("idle: releasing the audio device")
            teardown()
            status = "Nothing playing"
            return
        }
        // Re-tap when the set of tapped processes / bundle IDs changes (rare on macOS 26).
        if tapKey(procs) != tappedKey { rebuild() }
    }

    private func checkDirect(_ renderer: Renderer, now: Double) {
        let input = renderer.mirror.takePeak()
        let output = bridge.takeOutputPeak()
        observeDelay(peak:output)
        let rules = effective
        let single = !localOnly && rules.fallback == .local
            && rules.members(.both).count == 1 && rules.members(.remote).isEmpty
        let ready = bridge.playing && now - bridge.sampleTime < 0.8
        let silent = ready && input == 0 && output == 0
        var running = false
        if !calibrating && (silent || now-lastAppScan >= (tapsByBundle ? 4.5 : 0.5)) {
            lastAppScan = now
            let procs = audioProcesses()
            learnHelpers(procs)
            if tapKey(procs) != tappedKey { rebuild(); return }
            running = procs.contains { $0.playing && rules.route($0.appID) != .local }
        }
        let observation = signalMonitor.update(now:now, input:input, output:output,
            scale:bridge.depth.scale, ready:ready && !calibrating,
            recovering:bridge.correcting || (ready && bufferMS > 5800),
            running:running, canRepair:single)
        if observation.repair {
            captureLog.notice("Active source, silent input for 6s. Reattaching tap, queue=\(self.bufferMS)ms")
            teardown(keepMonitor:true)
            build()
            return
        }
        if directState != observation.state {
            if observation.state == .noSignal { captureLog.notice("No input while source reports active output") }
            if directState == .noSignal && observation.state.hasAudio { captureLog.notice("Input restored") }
            directState = observation.state
        }
    }

    private func stop() {
        switchID = UUID()
        queueGuard = QueueGuard()
        stallRecovery = StallRecovery()
        speakerWork?.cancel()
        speakerWork = nil
        speakerID = nil
        if direct { hasAirPlay = false }
        reconnecting = false
        resetEstimate()
        watchTimer?.invalidate(); watchTimer = nil
        if let block = outputListener {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(systemObject, &addr, .main, block)
            outputListener = nil
        }
        teardown()
        bufferMS = 0
        bridge.stop()
        status = "Off"
        level = 0
    }

    /// Calibration hook: route `process`'s audio through the probe delay line (or stop).
    func setProbe(_ process: AudioObjectID?) {
        probeProcess = process
        rebuild()
    }

    // MARK: What to tap

    private func learnHelpers(_ procs: [AudioProcess]) {
        var changed = false
        for p in procs where p.bundleID != p.appID && helperApps[p.bundleID] == nil {
            helperApps[p.bundleID] = p.appID; changed = true
        }
        if changed { defaults.set(helperApps, forKey: "helperApps") }
    }

    private func targets(_ route: Route, _ procs: [AudioProcess]) -> (global: Bool, bundles: [String], processes: [AudioObjectID]) {
        let rules = effective
        let ids = rules.members(route)
        let bundles = ids.union(helperApps.filter { ids.contains($0.value) }.keys)
        return (route == rules.fallback, bundles.sorted(), procs.filter { ids.contains($0.appID) }.map(\.object).sorted())
    }

    private func tapKey(_ procs: [AudioProcess]) -> String {
        [Route.both, direct ? .remote : .local].map { route in
            let t = targets(route, procs)
            if t.global && t.bundles.isEmpty { return "all" }
            if tapsByBundle { return t.bundles.joined(separator: ",") }
            return t.processes.map(String.init).joined(separator: ",")
        }.joined(separator: "|")
    }

    /// AirSync itself and the calibration helper never belong to any tap.
    private var ownProcesses: [AudioObjectID] {
        var own: [AudioObjectID] = []
        let me = processObject(pid: getpid())
        if me != kAudioObjectUnknown { own.append(me) }
        if let probe = probeProcess { own.append(probe) }
        return own
    }

    private func tapDescription(_ route: Route, _ procs: [AudioProcess]) -> CATapDescription? {
        let t = targets(route, procs)
        if t.global && t.bundles.isEmpty { return CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcesses) }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            guard t.global || !t.bundles.isEmpty else { return nil }
            let d = t.global ? CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcesses)
                             : CATapDescription(stereoMixdownOfProcesses: [])
            d.bundleIDs = t.bundles
            d.isProcessRestoreEnabled = true
            return d
        }
        #endif
        if t.global { return CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcesses + t.processes) }
        return t.processes.isEmpty ? nil : CATapDescription(stereoMixdownOfProcesses: t.processes)
    }

    func refreshApps() {
        let a = audioApps(selected: Set(routing.overrides.keys))
        if a != apps { apps = a }
    }

    private func build() {
        let procs = audioProcesses()
        learnHelpers(procs)
        tappedKey = tapKey(procs)
        // Each engine requires a different system output to avoid a feedback loop.
        guard direct ? (!defaultOutputIsAirPlay() && activeUID == localUID) : defaultOutputIsAirPlay() else {
            status = direct ? "Output changed. Reconnect AirPlay." : "Select an AirPlay speaker in Sound"
            return
        }
        let both = tapDescription(.both, procs)
        let secondary = tapDescription(direct ? .remote : .local, procs)
        guard let first = both ?? secondary else {
            status = direct ? "Choose an app to send and start playback." : "Waiting for audio"
            return
        }
        localOnly = both == nil

        let otherDelay = !direct && othersSync ? max(0, (airplayReportedLatency() ?? 0) - macLatency) : 0
        let plan = CapturePlan(primary:first, secondary:localOnly ? nil : secondary,
                               probe:probeProcess, outputUID:direct ? activeUID : localUID,
                               directRate:direct ? bridge.rate : nil, solo:localOnly,
                               delayMS:!direct && localOnly ? otherDelay * 1000 : delayMs,
                               probeDelayMS:probeDelayMs, otherDelay:otherDelay)
        let device = CaptureDevice()
        if !direct {
            // System calibration expects the probe line immediately after setProbe.
            do {
                let output = try device.open(plan)
                systemCapture = device
                attach(output)
            } catch { captureFailed(error) }
            return
        }

        status = "Ready"
        directState = .starting
        let hint = DispatchWorkItem { [weak self] in
            guard let self, self.directState == .starting else { return }
            self.directState = .access
        }
        accessHint = hint
        DispatchQueue.main.asyncAfter(deadline:.now()+2,execute:hint)
        captureLane.start(open:{ try device.open(plan) },close:device.close) { [weak self] result in
            guard let self else { return }
            self.accessHint?.cancel()
            self.accessHint = nil
            guard self.enabled, self.direct, self.directState.startingCapture else { return }
            let hz = caGet(systemOutput(), kAudioDevicePropertyNominalSampleRate, Double(0))
            guard self.localUID == plan.outputUID, !defaultOutputIsAirPlay(),
                  (8000...192000).contains(hz), Int(hz) == self.bridge.rate else {
                self.followOutput()
                return
            }
            switch result {
            case .success(let output): self.attach(output)
            case .failure(let error): self.captureFailed(error)
            }
        }
    }

    private func attach(_ output: CaptureDevice.Output) {
        renderer = output.renderer
        sampleRate = output.rate
        if direct {
            bridge.mix = output.renderer.directMix
            directState = .waiting
            captureLog.notice("Capture started at \(self.sampleRate) Hz")
        }
        applyParams()
        silentSince = nil
        status = localOnly ? (direct ? "AirPlay only" : "Mac only") : "Ready"
    }

    private func captureFailed(_ error: Error) {
        teardown()
        status = (error as? CaptureError)?.message ?? error.localizedDescription
        captureLog.error("Capture failed: \(self.status, privacy:.public)")
    }

    private func teardown(keepMonitor: Bool = false) {
        accessHint?.cancel()
        accessHint = nil
        captureLane.stop()
        systemCapture?.close()
        systemCapture = nil
        if !keepMonitor { signalMonitor = SignalMonitor() }
        bridge.mix = nil
        renderer = nil
        if sending { directState = .idle }
    }
}
