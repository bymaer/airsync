import AVFoundation

extension Engine {
    // Unlike the system-output mode, the direct renderer injects a local reference
    // without delaying it. The microphone measures both paths including AVPlayer.
    func calibrateDirect() {
        guard direct, sending, !calibrating, let mix = bridge.mix, mix.includeLocal,
              bridge.playing, sampleRate >= 40000 else {
            status = "Play on both outputs at 44.1 kHz or higher first."
            return
        }
        let session = bridge.epoch
        let uid = localUID
        let name = receiver
        calibrating = true
        status = "Waiting for microphone…"
        func valid() -> Bool {
            direct && sending && bridge.epoch == session && bridge.mix === mix && localUID == uid && receiver == name
        }
        func finish(_ message: String) {
            mix.cancelPing()
            mix.setDucking(false)
            calibrating = false
            if valid() { status = message }
        }
        func train(_ attempt: Int, _ values: [Double]) {
            guard valid() else { finish("Sync interrupted"); return }
            if attempt >= 3 || (values.count == 2 && abs(values[0]-values[1]) <= 3) {
                guard let result = combine(values), (150...5800).contains(result.delay) else {
                    finish("Couldn’t hear both outputs reliably. Delay unchanged.")
                    return
                }
                delayMs = result.delay.rounded()
                finish("In sync")
                return
            }
            let mic = MicRecorder(seconds: 8)
            guard mic.sampleRate >= 40000 else { finish("Use a microphone at 44.1 kHz or higher."); return }
            do { try mic.start() } catch { finish(error.localizedDescription); return }
            status = "Listening… \(attempt + 1) of 3"
            DispatchQueue.main.asyncAfter(deadline:.now()+0.3) { if valid() { mix.ping() } }
            DispatchQueue.main.asyncAfter(deadline:.now()+8) {
                let samples = mic.stop()
                guard valid() else { finish("Sync interrupted"); return }
                let rate = mic.sampleRate
                DispatchQueue.global(qos:.userInitiated).async {
                    let result = analyse(samples, sampleRate:rate, tolerateMiss:true)
                    DispatchQueue.main.async {
                        var next = values
                        if let a = result, a.confidence >= 6, a.spreadMs <= 3,
                           (150...5800).contains(a.gapMs) { next.append(a.gapMs) }
                        train(attempt+1, next)
                    }
                }
            }
        }
        AVCaptureDevice.requestAccess(for:.audio) { granted in
            DispatchQueue.main.async {
                guard granted else { finish("No microphone access"); return }
                guard valid() else { finish("Sync interrupted"); return }
                guard self.bridge.bufferedMS <= 5800 else { finish("Wait for AirPlay to settle."); return }
                mix.setDucking(true)
                self.status = "Lowering music…"
                // Let the already queued full-level music clear the remote speaker.
                let wait = max(0.5,Double(self.bridge.bufferedMS)/1000 + 0.25)
                DispatchQueue.main.asyncAfter(deadline:.now()+wait) { train(0, []) }
            }
        }
    }
}
