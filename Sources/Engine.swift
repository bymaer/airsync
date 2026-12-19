import Foundation
import CoreAudio
import AudioToolbox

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
        mirror.beginCycle(); probe?.beginCycle(); others?.beginCycle()
        defer { mirror.endCycle(); probe?.endCycle(); others?.endCycle() }
        for i in 0..<n {
            let l = sample(0, i)
            let r = nIn > 1 ? sample(1, i) : l
            var (ol, or) = mirror.process(l, r)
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

    @Published var enabled = false { didSet { if enabled != oldValue { enabled ? start() : stop() } } }
    @Published var delayMs: Double {
        didSet { defaults.set(delayMs, forKey: "delayMs"); applyParams() }
    }
    /// Mirror every app (true) or only `mirrorApps`.
    @Published var mirrorAll: Bool {
        didSet { defaults.set(mirrorAll, forKey: "mirrorAll"); rebuild() }
    }
    /// Bundle IDs of the apps played on both the HomePod and the Mac.
    @Published var mirrorApps: Set<String> {
        didSet { defaults.set(mirrorApps.sorted(), forKey: "mirrorApps"); rebuild() }
    }
    /// Apps that have audio right now (for the menu).
    @Published var apps: [AudioApp] = []
    /// Pull every app that is not mirrored off the AirPlay speaker and play it on the Mac.
    @Published var othersOnMac: Bool {
        didSet { defaults.set(othersOnMac, forKey: "othersOnMac"); rebuild() }
    }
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

    private var taps: [AudioObjectID] = []
    private var aggID = AudioObjectID(kAudioObjectUnknown)
    private var procID: AudioDeviceIOProcID?
    private(set) var renderer: Renderer?
    private(set) var sampleRate: Double = 48000
    private var tappedKey = ""
    /// Helper bundle ID → app bundle ID, remembered so a bundle-ID tap covers helpers too.
    private var helperApps: [String: String]
    private var watchTimer: Timer?
    private var silentSince: Date?
    private var outputListener: AudioObjectPropertyListenerBlock?
    private let ioQueue = DispatchQueue(label: "airsync.io", qos: .userInteractive)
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
        delayMs = defaults.object(forKey: "delayMs") as? Double ?? 2000
        mirrorAll = defaults.bool(forKey: "mirrorAll")
        mirrorApps = Set(defaults.stringArray(forKey: "mirrorApps") ?? ["com.spotify.client"])
        helperApps = defaults.dictionary(forKey: "helperApps") as? [String: String] ?? [:]
        othersOnMac = defaults.object(forKey: "othersOnMac") as? Bool ?? true
        othersSync = defaults.object(forKey: "othersSync") as? Bool ?? true
        deviceUID = defaults.string(forKey: "deviceUID") ?? "BuiltInSpeakerDevice"
    }

    func debug(_ s: String) {
        guard log else { return }
        let t = String(format: "%.3f", Date().timeIntervalSince1970)
        FileHandle.standardError.write("[\(t)] \(s)\n".data(using: .utf8)!)
    }

    // MARK: Volumes

    func refreshVolumes() {
        macVolume = getVolume(deviceID(uid: deviceUID)) ?? 0
        let hp = getVolume(airplayDevice())
        hasAirPlay = hp != nil
        homeVolume = hp ?? 0
    }
    func setMacVolume(_ v: Double) { macVolume = v; setVolume(deviceID(uid: deviceUID), v) }
    func setHomeVolume(_ v: Double) { homeVolume = v; setVolume(airplayDevice(), v) }

    // MARK: Lifecycle

    private func applyParams() {
        guard let r = renderer else { return }
        r.mirror.delayFrames = Int((delayMs / 1000 * sampleRate).rounded())
        r.probe?.delayFrames = Int((probeDelayMs / 1000 * sampleRate).rounded())
        let others = othersSync ? max(0, (airplayReportedLatency() ?? 0) - macLatency) : 0
        r.others?.delayFrames = Int((others * sampleRate).rounded())
    }

    func rebuild() {
        guard enabled else { return }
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
            guard let self, self.enabled, !self.calibrating else { return }
            self.debug("default output changed")
            self.rebuild()
        }
        var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                              mScope: kAudioObjectPropertyScopeGlobal,
                                              mElement: kAudioObjectPropertyElementMain)
        AudioObjectAddPropertyListenerBlock(systemObject, &addr, .main, block)
        outputListener = block
        build()
    }

    private func tick() {
        guard enabled else { return }
        level = renderer?.mirror.takePeak() ?? 0
        debug("status=\(status) level=\(level)")
        guard !calibrating else { return }

        let procs = audioProcesses()
        learnHelpers(procs)
        let playing = mirrored(procs).contains { $0.playing }
        if renderer == nil {
            // Idle or waiting: come back as soon as a mirrored app plays (and AirPlay is selected).
            if playing && defaultOutputIsAirPlay() { build() }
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

    private func stop() {
        watchTimer?.invalidate(); watchTimer = nil
        if let block = outputListener {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                                                  mScope: kAudioObjectPropertyScopeGlobal,
                                                  mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(systemObject, &addr, .main, block)
            outputListener = nil
        }
        teardown()
        status = "Off"
        level = 0
    }

    /// Calibration hook: route `process`'s audio through the probe delay line (or stop).
    func setProbe(_ process: AudioObjectID?) {
        probeProcess = process
        rebuild()
    }

    private func makeTap(_ d: CATapDescription, _ name: String, muted: Bool) -> String? {
        d.uuid = UUID()
        d.muteBehavior = muted ? .muted : .unmuted
        d.isPrivate = true
        d.name = name
        var id = AudioObjectID(kAudioObjectUnknown)
        let err = AudioHardwareCreateProcessTap(d, &id)
        guard err == noErr else { status = "Tap error \(err)"; return nil }
        taps.append(id)
        return d.uuid.uuidString
    }

    // MARK: What to tap

    private func mirrored(_ procs: [AudioProcess]) -> [AudioProcess] {
        mirrorAll ? procs : procs.filter { mirrorApps.contains($0.appID) }
    }

    private func learnHelpers(_ procs: [AudioProcess]) {
        var changed = false
        for p in procs where p.bundleID != p.appID && helperApps[p.bundleID] == nil {
            helperApps[p.bundleID] = p.appID; changed = true
        }
        if changed { defaults.set(helperApps, forKey: "helperApps") }
    }

    /// Bundle IDs for a macOS 26 tap: the mirrored apps and every helper seen for them.
    private var mirrorBundleIDs: [String] {
        (mirrorApps.union(helperApps.filter { mirrorApps.contains($0.value) }.keys)).sorted()
    }

    /// Identity of what the taps cover; a change means re-tapping.
    private func tapKey(_ procs: [AudioProcess]) -> String {
        if mirrorAll { return "all" }
        if tapsByBundle { return mirrorBundleIDs.joined(separator: ",") }
        return mirrored(procs).map { String($0.object) }.sorted().joined(separator: ",")
    }

    /// AirSync itself and the calibration helper never belong to any tap.
    private var ownProcesses: [AudioObjectID] {
        var own: [AudioObjectID] = []
        let me = processObject(pid: getpid())
        if me != kAudioObjectUnknown { own.append(me) }
        if let probe = probeProcess { own.append(probe) }
        return own
    }

    private func mirrorTapDescription(_ procs: [AudioProcess]) -> CATapDescription {
        if mirrorAll { return CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcesses) }
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let d = CATapDescription(stereoMixdownOfProcesses: [])
            d.bundleIDs = mirrorBundleIDs
            d.isProcessRestoreEnabled = true
            return d
        }
        #endif
        return CATapDescription(stereoMixdownOfProcesses: mirrored(procs).map(\.object))
    }

    private func othersTapDescription(_ procs: [AudioProcess]) -> CATapDescription {
        #if compiler(>=6.2)
        if #available(macOS 26.0, *) {
            let d = CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcesses)
            d.bundleIDs = mirrorBundleIDs
            d.isProcessRestoreEnabled = true
            return d
        }
        #endif
        return CATapDescription(stereoGlobalTapButExcludeProcesses: ownProcesses + mirrored(procs).map(\.object))
    }

    func refreshApps() {
        let a = audioApps(selected: mirrorApps)
        if a != apps { apps = a }
    }

    func setMirrored(_ id: String, _ on: Bool) {
        if on { mirrorApps.insert(id) } else { mirrorApps.remove(id) }
    }

    private func build() {
        let procs = audioProcesses()
        learnHelpers(procs)
        tappedKey = tapKey(procs)
        // Without the AirPlay output there is nothing to sync to, and mirroring would echo.
        guard defaultOutputIsAirPlay() else { status = "Choose your HomePod as the sound output"; return }
        guard !mirrored(procs).isEmpty else { status = "Waiting for music"; return }

        func entry(_ uid: String) -> [String: Any] {
            [kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: uid]
        }
        // Tap order defines input channel order: mirrored, [probe], [others].
        guard let mirrorUID = makeTap(mirrorTapDescription(procs), "AirSync mirror", muted: false)
        else { teardown(); return }
        var tapList = [entry(mirrorUID)]
        if let probe = probeProcess {
            guard let uid = makeTap(CATapDescription(stereoMixdownOfProcesses: [probe]),
                                    "AirSync probe", muted: false) else { teardown(); return }
            tapList.append(entry(uid))
        }
        let others = othersOnMac && !mirrorAll
        if others {
            guard let uid = makeTap(othersTapDescription(procs), "AirSync others", muted: true)
            else { teardown(); return }
            tapList.append(entry(uid))
        }

        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AirSync",
            kAudioAggregateDeviceUIDKey: "airsync-" + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: deviceUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: deviceUID]],
            kAudioAggregateDeviceTapListKey: tapList,
        ]
        var err = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &aggID)
        guard err == noErr else { status = "Aggregate error \(err)"; teardown(); return }

        sampleRate = caGet(aggID, kAudioDevicePropertyNominalSampleRate, Float64(48000))
        let r = Renderer(sampleRate: sampleRate, probe: probeProcess != nil, others: others)
        renderer = r
        applyParams()

        err = AudioDeviceCreateIOProcIDWithBlock(&procID, aggID, ioQueue) { _, inData, _, outData, _ in
            r.render(inData, outData)
        }
        guard err == noErr, let procID else { status = "IOProc error \(err)"; teardown(); return }
        err = AudioDeviceStart(aggID, procID)
        guard err == noErr else { status = "Start error \(err)"; teardown(); return }

        silentSince = nil
        status = "Playing on Mac and HomePod"
    }

    private func teardown() {
        if aggID != kAudioObjectUnknown {
            if let procID {
                AudioDeviceStop(aggID, procID)
                AudioDeviceDestroyIOProcID(aggID, procID)
            }
            AudioHardwareDestroyAggregateDevice(aggID)
        }
        for t in taps { AudioHardwareDestroyProcessTap(t) }
        taps = []
        procID = nil
        aggID = AudioObjectID(kAudioObjectUnknown)
        renderer = nil
    }
}
