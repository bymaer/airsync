import CoreAudio
import AudioToolbox
import Foundation

/// A snapshot made on the main thread. The audio worker never reads mutable UI state.
struct CapturePlan {
    let primary: CATapDescription
    let secondary: CATapDescription?
    let probe: AudioObjectID?
    let outputUID: String
    let directRate: Int?
    let solo: Bool
    let delayMS: Double
    let probeDelayMS: Double
    let otherDelay: Double

    // Keep normal Mac playback during the system permission dialog. A remote-only
    // route must never become audible locally just because its tap isn't read yet.
    var primaryPolicy: CATapMuteBehavior {
        if solo { return .muted }
        return directRate == nil ? .unmuted : .mutedWhenTapped
    }
}

struct CaptureError: Error {
    let message: String
    init(_ message: String) { self.message = message }
}

/// All resources for one attempt have one owner, including partial starts.
final class CaptureDevice {
    private var taps = [AudioObjectID]()
    private var aggregate = AudioObjectID(kAudioObjectUnknown)
    private var proc: AudioDeviceIOProcID?
    private var started = false
    private let ioQueue = DispatchQueue(label: "airsync.io", qos: .userInteractive)

    private func tap(_ d: CATapDescription, _ name: String, _ policy: CATapMuteBehavior) throws -> [String:Any] {
        d.uuid = UUID()
        d.muteBehavior = policy
        d.isPrivate = true
        d.name = name
        var id = AudioObjectID(kAudioObjectUnknown)
        let err = AudioHardwareCreateProcessTap(d, &id)
        guard err == noErr else { throw CaptureError("Couldn’t capture audio (\(err)). Check System Audio Recording access.") }
        taps.append(id)
        return [kAudioSubTapDriftCompensationKey: true, kAudioSubTapUIDKey: d.uuid.uuidString]
    }

    struct Output {
        let renderer: Renderer
        let rate: Double
    }

    func open(_ plan: CapturePlan) throws -> Output {
        defer { if !started { close() } }
        let direct = plan.directRate != nil
        // This order is also the renderer's input channel layout.
        var list = [try tap(plan.primary, "AirSync primary", plan.primaryPolicy)]
        if let probe = plan.probe {
            list.append(try tap(CATapDescription(stereoMixdownOfProcesses: [probe]), "AirSync probe", .unmuted))
        }
        if let second = plan.secondary {
            list.append(try tap(second, "AirSync others", .muted))
        }
        let desc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "AirSync",
            kAudioAggregateDeviceUIDKey: "airsync-" + UUID().uuidString,
            kAudioAggregateDeviceMainSubDeviceKey: plan.outputUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [[kAudioSubDeviceUIDKey: plan.outputUID]],
            kAudioAggregateDeviceTapListKey: list,
        ]
        var err = AudioHardwareCreateAggregateDevice(desc as CFDictionary, &aggregate)
        guard err == noErr else { throw CaptureError("Couldn’t connect the audio output (\(err)). Check the selected device.") }
        let hz = caGet(aggregate, kAudioDevicePropertyNominalSampleRate, Float64(0))
        guard (8000...192000).contains(hz) else { throw CaptureError("Unsupported output rate. Check Audio MIDI Setup.") }
        let hasSecond = plan.secondary != nil
        let r = Renderer(sampleRate:hz, probe:plan.probe != nil, others:!direct && hasSecond)
        if let rate = plan.directRate {
            guard Int(hz) == rate else { throw CaptureError("Output rate changed. Reconnect AirPlay.") }
            r.directMix = DirectMix(rate:hz,local:!plan.solo,second:hasSecond)
        }
        r.mirror.delayFrames = Int((plan.delayMS / 1000 * hz).rounded())
        r.probe?.delayFrames = Int((plan.probeDelayMS / 1000 * hz).rounded())
        r.others?.delayFrames = Int((plan.otherDelay * hz).rounded())
        err = AudioDeviceCreateIOProcIDWithBlock(&proc, aggregate, ioQueue) { _, input, _, output, _ in
            r.render(input,output)
        }
        guard err == noErr, let proc else { throw CaptureError("Couldn’t prepare audio (\(err)). Try connecting again.") }
        err = AudioDeviceStart(aggregate,proc)
        guard err == noErr else { throw CaptureError("Couldn’t start audio (\(err)). Check System Audio Recording access.") }
        started = true
        return Output(renderer:r,rate:hz)
    }

    func close() {
        if let proc {
            if started { AudioDeviceStop(aggregate,proc) }
            AudioDeviceDestroyIOProcID(aggregate,proc)
        }
        if aggregate != kAudioObjectUnknown { AudioHardwareDestroyAggregateDevice(aggregate) }
        for id in taps { AudioHardwareDestroyProcessTap(id) }
        started = false
        proc = nil
        aggregate = AudioObjectID(kAudioObjectUnknown)
        taps.removeAll()
    }
}

/// Public methods and completions run on main. Core Audio can wait indefinitely
/// for a permission dialog. Serialize teardown before the next start even if
/// Stop arrives during that wait. Cancelled completions never attach their mix.
final class CaptureLane {
    private let queue = DispatchQueue(label:"AirSync.capture", qos:.userInitiated)
    private var pending: DispatchWorkItem?
    private var cleanup: (() -> Void)?
    private var generation = UUID()

    func start(open: @escaping () throws -> CaptureDevice.Output,
               close: @escaping () -> Void,
               complete: @escaping (Result<CaptureDevice.Output,Error>) -> Void) {
        stop()
        let id = generation
        cleanup = close
        let work = DispatchWorkItem {
            let result = Result { try open() }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.generation == id else { return }
                self.pending = nil
                complete(result)
            }
        }
        pending = work
        queue.async(execute:work)
    }

    func stop() {
        generation = UUID()
        pending?.cancel()
        pending = nil
        if let cleanup { queue.async { cleanup() } }
        cleanup = nil
    }
}
