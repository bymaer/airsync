import Foundation
import AVFoundation
import Accelerate
import CoreAudio

// Closed-loop acoustic calibration.
//
// A helper process (this binary with --chirp-player) plays a train of six short
// near-ultrasonic chirps (16 → 19.5 kHz) to the system output, i.e. the AirPlay speaker,
// exactly like a music app does. AirSync taps that process the same way it taps mirrored apps and
// plays it on the Mac through a separate "probe" delay line set 500 ms *shorter* than the
// current delay, so the Mac copy is guaranteed to arrive first.
//
// The microphone hears every chirp twice: Mac copy, then HomePod. With g = gap between them,
//
//     correct delay = probe delay + g
//
// No clocks or timestamps are involved (the mic's own latency cancels), and the music on the
// Mac is untouched because the chirps travel in their own channel.

let chirpPeak: Float = 0.06
let chirpSeconds = 0.04
/// Irregular spacing, so a train can't line up with a shifted copy of itself.
let chirpPattern: [Double] = [0, 0.23, 0.51, 0.74, 1.02, 1.31]
private let probeLead = 0.5          // s the probe copy runs ahead of the current delay

func makeChirp(sampleRate: Double, amplitude: Float) -> [Float] {
    let n = Int(chirpSeconds * sampleRate)
    let f0 = 16_000.0, f1 = 19_500.0
    return (0..<n).map { i in
        let t = Double(i) / sampleRate
        let phase = 2 * Double.pi * (f0 * t + (f1 - f0) * t * t / (2 * chirpSeconds))
        let w = 0.5 - 0.5 * cos(2 * Double.pi * Double(i) / Double(n - 1))   // Hann
        return amplitude * Float(w * sin(phase))
    }
}

// MARK: - Helper process

/// Entry point for `AirSync --chirp-player`: plays a chirp train on the system output every
/// time it receives SIGUSR1; AirSync terminates it when done.
func runChirpPlayer() -> Never {
    let engine = AVAudioEngine()
    let node = AVAudioPlayerNode()
    let sr = engine.outputNode.outputFormat(forBus: 0).sampleRate
    let mono = AVAudioFormat(standardFormatWithSampleRate: sr, channels: 1)!
    engine.attach(node)
    engine.connect(node, to: engine.mainMixerNode, format: mono)
    do { try engine.start() } catch { exit(1) }
    node.play()                                      // silent until a train: makes us an audio process

    let chirp = makeChirp(sampleRate: sr, amplitude: chirpPeak)
    let length = Int((chirpPattern.last! + chirpSeconds + 0.1) * sr)
    let buf = AVAudioPCMBuffer(pcmFormat: mono, frameCapacity: AVAudioFrameCount(length))!
    buf.frameLength = buf.frameCapacity
    let p = buf.floatChannelData![0]
    p.initialize(repeating: 0, count: length)
    for t in chirpPattern { p.advanced(by: Int(t * sr)).update(from: chirp, count: chirp.count) }

    signal(SIGUSR1, SIG_IGN)
    let src = DispatchSource.makeSignalSource(signal: SIGUSR1, queue: .main)
    src.setEventHandler { node.scheduleBuffer(buf, at: nil) }
    src.resume()
    // Never outlive AirSync by long, even if it crashes.
    DispatchQueue.main.asyncAfter(deadline: .now() + 120) { exit(0) }
    withExtendedLifetime(src) { RunLoop.current.run() }
    exit(0)
}

// MARK: - Calibration

struct CalibrationResult {
    let delayMs: Double
    let values: [Double]      // one per train
}

final class MicRecorder {
    private let engine = AVAudioEngine()
    private let lock = NSLock()
    private let buf: UnsafeMutablePointer<Float>
    private let cap: Int
    private var count = 0
    let sampleRate: Double

    init(seconds: Double) {
        sampleRate = engine.inputNode.outputFormat(forBus: 0).sampleRate
        cap = max(1, Int(seconds * sampleRate))
        buf = .allocate(capacity: cap)
        buf.initialize(repeating: 0, count: cap)
    }
    deinit { buf.deallocate() }

    func start() throws {
        engine.inputNode.installTap(onBus: 0, bufferSize: 2048, format: nil) { [self] pb, _ in
            guard let c = pb.floatChannelData?[0] else { return }
            lock.lock(); defer { lock.unlock() }
            let m = min(Int(pb.frameLength), cap - count)
            if m > 0 { buf.advanced(by: count).update(from: c, count: m) }
            count += m
        }
        do { try engine.start() } catch {
            engine.inputNode.removeTap(onBus: 0)     // the tap block retains self
            throw error
        }
    }

    /// Stops recording and returns a copy of the samples.
    func stop() -> [Float] {
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        lock.lock(); defer { lock.unlock() }
        return Array(UnsafeBufferPointer(start: buf, count: count))
    }
}

/// Combines per-train results. AirPlay places audio on a grid of 352-frame packets
/// (7.98 ms at 44.1 kHz) and the HomePod's offset can sit in either of two neighbouring
/// slots; when both show up we aim for the middle, so the error never exceeds ±4 ms.
func combine(_ v: [Double]) -> (delay: Double, jitter: Double)? {
    guard v.count >= 2 else { return nil }
    // Drop stray results (a train disturbed by noise) more than 10 ms from the median.
    let sorted = v.sorted()
    let median = sorted[sorted.count / 2]
    let s = sorted.filter { abs($0 - median) <= 10 }
    guard s.count >= 2 else { return nil }
    guard s.count > 1, s.last! - s.first! > 3 else { return (s.reduce(0, +) / Double(s.count), (s.last! - s.first!) / 2) }
    var split = 1, widest = 0.0
    for i in 1..<s.count where s[i] - s[i - 1] > widest { widest = s[i] - s[i - 1]; split = i }
    let lo = s[..<split], hi = s[split...]
    // Each slot must be tight, and the two slots about one packet apart; anything else means
    // the measurement was disturbed (CPU load, noise) and should be repeated.
    guard lo.last! - lo.first! <= 2, hi.last! - hi.first! <= 2, s.last! - s.first! <= 12 else { return nil }
    let a = lo.reduce(0, +) / Double(lo.count), b = hi.reduce(0, +) / Double(hi.count)
    return ((a + b) / 2, (b - a) / 2)
}

extension Engine {
    /// - Parameter apply: false = measure and log only (used by --monitor).
    func calibrate(apply: Bool = true, trains: Int = 5, done: ((CalibrationResult?) -> Void)? = nil) {
        if direct { if apply { calibrateDirect() }; done?(nil); return }
        guard enabled, renderer != nil, !localOnly, !calibrating else {
            status = "Play some music first"; done?(nil); return
        }
        AVCaptureDevice.requestAccess(for: .audio) { ok in
            DispatchQueue.main.async {
                guard ok else { self.status = "No microphone access"; done?(nil); return }
                self.runCalibration(apply: apply, trains: trains, done: done)
            }
        }
    }

    private func runCalibration(apply: Bool, trains: Int, done: ((CalibrationResult?) -> Void)?) {
        // --test-gapfill: put the Mac copy 1 s *after* the HomePod and rebuild the audio device
        // while the chirps sit inside the delay line. If the gap fill is exact, the result
        // matches a normal calibration.
        let gapTest = CommandLine.arguments.contains("--test-gapfill")
        let window = gapTest ? 6.0 : 4.5
        calibrating = true
        status = "Listening…"

        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: Bundle.main.executablePath ?? CommandLine.arguments[0])
        helper.arguments = ["--chirp-player"]
        let finish = { (r: CalibrationResult?, msg: String) in
            if helper.isRunning { helper.terminate() }
            if self.probeProcess != nil { self.setProbe(nil) }
            self.calibrating = false
            self.status = msg
            done?(r)
        }
        do { try helper.run() } catch { finish(nil, "Could not start chirp player"); return }

        // 1. Wait for the helper to become an audio process, then route it through the probe line.
        func waitForProcess(_ tries: Int) {
            let obj = processObject(pid: helper.processIdentifier)
            guard obj != kAudioObjectUnknown else {
                if tries > 0 && helper.isRunning {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { waitForProcess(tries - 1) }
                } else { finish(nil, "Calibration failed: chirp player not seen") }
                return
            }
            // The probe copy must reach the Mac *before* the HomePod. Anchor it to the smaller of
            // the current delay and the latency AirPlay reports, so a wildly wrong slider can't
            // swap the two arrivals.
            let anchor = min(delayMs, (airplayReportedLatency() ?? delayMs / 1000) * 1000)
            probeDelayMs = gapTest ? anchor + 1000 : max(0, anchor - probeLead * 1000)
            setProbe(obj)
            guard renderer?.probe != nil else { finish(nil, "Calibration failed: \(status)"); return }
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) { train(0, []) }
        }

        // 2. One train per window: start the mic, trigger the helper, record, analyse.
        func train(_ k: Int, _ values: [Double]) {
            guard enabled, renderer?.probe != nil else { finish(nil, "Calibration interrupted"); return }
            guard k < trains else {
                guard values.count >= 2 else {
                    finish(nil, "Couldn't hear both speakers. Try a quieter room."); return
                }
                guard let (delay, jitter) = combine(values) else {
                    debug("calib values=\(values) inconsistent")
                    finish(nil, "Couldn't sync — try again in a quieter moment"); return
                }
                debug(String(format: "calib values=%@ -> %.2f ms (±%.1f)",
                             values.map { String(format: "%.2f", $0) }.joined(separator: ","), delay, jitter))
                if apply { delayMs = (delay * 10).rounded() / 10 }
                finish(CalibrationResult(delayMs: delay, values: values),
                       jitter >= 1 ? String(format: "In sync (within ±%.0f ms)", jitter) : "In sync")
                return
            }
            let mic = MicRecorder(seconds: window)
            guard mic.sampleRate > 0 else { finish(nil, "No microphone found"); return }
            do { try mic.start() } catch { finish(nil, "Microphone failed: \(error.localizedDescription)"); return }
            let probeDelay = probeDelayMs
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { kill(helper.processIdentifier, SIGUSR1) }
            if gapTest {
                DispatchQueue.main.asyncAfter(deadline: .now() + 1.95) {
                    self.debug("gap test: rebuilding with chirps in flight"); self.rebuild()
                }
            }
            status = "Listening… \(k + 1) of \(trains)"
            DispatchQueue.main.asyncAfter(deadline: .now() + window) {
                let x = mic.stop()
                DispatchQueue.global(qos: .userInitiated).async {
                    let res = analyse(x, sampleRate: mic.sampleRate)
                    DispatchQueue.main.async {
                        var values = values
                        if let res, res.confidence >= 6, res.spreadMs <= 3 {
                            let d = gapTest ? probeDelay - res.gapMs : probeDelay + res.gapMs
                            values.append(d)
                            self.debug(String(format: "train %d: %.2f ms spread=%.2f conf=%.0f", k, d, res.spreadMs, res.confidence))
                        } else {
                            self.debug(String(format: "train %d rejected: conf=%.1f spread=%.2f",
                                              k, res?.confidence ?? 0, res?.spreadMs ?? -1))
                        }
                        train(k + 1, values)
                    }
                }
            }
        }
        waitForProcess(40)
    }
}

// MARK: - Analysis

struct Analysis { let gapMs: Double; let spreadMs: Double; let confidence: Double; let gaps: [Double] }

/// Finds the chirp train twice in the recording (Mac copy first, HomePod second) and returns
/// the gap between them, measured per chirp with sub-sample precision.
func analyse(_ x: [Float], sampleRate sr: Double, tolerateMiss: Bool = false) -> Analysis? {
    let tpl = makeChirp(sampleRate: sr, amplitude: 1)
    guard x.count > tpl.count + Int(sr) else { return nil }
    let outN = x.count - tpl.count + 1
    var corr = [Float](repeating: 0, count: outN)
    vDSP_conv(x, 1, tpl, 1, &corr, 1, vDSP_Length(outN), vDSP_Length(tpl.count))   // correlation
    var mag = [Float](repeating: 0, count: outN)
    vDSP_vabs(corr, 1, &mag, 1, vDSP_Length(outN))

    // 1 ms envelope.
    let step = sr / 1000
    let ms = Int(Double(outN) / step)
    var env = [Float](repeating: 0, count: ms)
    mag.withUnsafeBufferPointer { m in
        for i in 0..<ms {
            let a = Int(Double(i) * step), b = min(outN, Int(Double(i + 1) * step))
            var v: Float = 0
            vDSP_maxv(m.baseAddress! + a, 1, &v, vDSP_Length(b - a))
            env[i] = v
        }
    }
    var sorted = env; sorted.sort()
    let median = max(sorted[sorted.count / 2], 1e-9)

    // In direct mode allow one obscured pulse per train. Verify the paired gaps below.
    let pat = chirpPattern.map { Int(($0 * 1000).rounded()) }
    let span = pat.last!
    func local(_ i: Int) -> Float { max(env[max(0, i - 1)], env[i], env[min(env.count - 1, i + 1)]) }
    var score = [Float](repeating: 0, count: max(0, ms - span - 1))
    for x in 0..<score.count {
        var low = Float.infinity, second = Float.infinity
        for offset in pat {
            let v = local(x+offset)
            if v < low { second = low; low = v }
            else if v < second { second = v }
        }
        score[x] = tolerateMiss ? second : low
    }
    guard let first = score.indices.max(by: { score[$0] < score[$1] }) else { return nil }
    // Second train: best score at least 150 ms away from the first.
    guard let second = score.indices.filter({ abs($0 - first) >= 150 }).max(by: { score[$0] < score[$1] })
    else { return nil }
    let conf = Double(min(score[first], score[second]) / median)
    let mac = min(first, second), air = max(first, second)

    // Sub-sample peak of |corr| near an expected millisecond, parabolic interpolation.
    func peak(_ msPos: Int) -> Double {
        let c = Int(Double(msPos) * step), w = Int(step * 2)
        let a = max(1, c - w), b = min(outN - 2, c + w)
        var best = a
        for i in a...b where mag[i] > mag[best] { best = i }
        let y0 = Double(mag[best - 1]), y1 = Double(mag[best]), y2 = Double(mag[best + 1])
        let d = (y0 - 2 * y1 + y2)
        let off = d == 0 ? 0 : 0.5 * (y0 - y2) / d
        return (Double(best) + off) / sr * 1000
    }
    let paired = tolerateMiss ? pat.filter {
        min(local(air+$0),local(mac+$0)) >= 6 * median
    } : pat
    guard paired.count >= 5 else { return nil }
    let gaps = paired.map { peak(air + $0) - peak(mac + $0) }
    let s = gaps.sorted()
    let gap = (s[(s.count-1)/2] + s[s.count/2]) / 2
    return Analysis(gapMs: gap, spreadMs: s.last! - s.first!, confidence: conf, gaps: gaps)
}

// MARK: - Diagnostics

extension Engine {
    /// --monitor: measure (without applying) every `interval` seconds and log, to watch drift.
    func monitor(interval: Double) {
        calibrate(apply: false, trains: 3) { r in
            if let r {
                self.debug(String(format: "monitor delay=%.2f values=%@", r.delayMs,
                                  r.values.map { String(format: "%.1f", $0) }.joined(separator: ",")))
            } else {
                self.debug("monitor: no result (\(self.status))")
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + interval) { self.monitor(interval: interval) }
        }
    }
}
