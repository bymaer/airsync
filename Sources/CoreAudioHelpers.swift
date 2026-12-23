import CoreAudio
import AudioToolbox
import Foundation

// MARK: - Property access

let systemObject = AudioObjectID(kAudioObjectSystemObject)

func caGet<T>(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
              scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal, _ def: T) -> T {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var value = def
    var size = UInt32(MemoryLayout<T>.size)
    _ = withUnsafeMutablePointer(to: &value) { AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0) }
    return value
}

func caString(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
              scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> String {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var str: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    let err = withUnsafeMutablePointer(to: &str) { AudioObjectGetPropertyData(id, &addr, 0, nil, &size, $0) }
    guard err == noErr, let s = str else { return "" }
    return s.takeRetainedValue() as String
}

func caList(_ id: AudioObjectID, _ sel: AudioObjectPropertySelector,
            scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [AudioObjectID] {
    var addr = AudioObjectPropertyAddress(mSelector: sel, mScope: scope, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return [] }
    var ids = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
    guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &ids) == noErr else { return [] }
    return ids
}

// MARK: - Devices

struct OutputDevice: Hashable, Identifiable {
    let uid: String
    let name: String
    var id: String { uid }
}

/// Local output devices (no AirPlay, aggregate or virtual ones).
func outputDevices() -> [OutputDevice] {
    caList(systemObject, kAudioHardwarePropertyDevices).compactMap { id in
        let streams = caList(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeOutput)
        let transport: UInt32 = caGet(id, kAudioDevicePropertyTransportType, 0)
        guard !streams.isEmpty,
              transport != kAudioDeviceTransportTypeAirPlay,
              transport != kAudioDeviceTransportTypeAggregate,
              transport != kAudioDeviceTransportTypeVirtual else { return nil }
        return OutputDevice(uid: caString(id, kAudioDevicePropertyDeviceUID), name: caString(id, kAudioObjectPropertyName))
    }
}

func deviceID(uid: String) -> AudioObjectID? {
    caList(systemObject, kAudioHardwarePropertyDevices).first { caString($0, kAudioDevicePropertyDeviceUID) == uid }
}

func airplayDevice() -> AudioObjectID? {
    caList(systemObject, kAudioHardwarePropertyDevices).first {
        caGet($0, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeAirPlay
    }
}

/// Output latency the AirPlay device reports to apps (seconds). Video players delay
/// the picture by this much, so other apps' sound must be delayed by it too.
func airplayReportedLatency() -> Double? {
    guard let d = airplayDevice() else { return nil }
    let out = kAudioObjectPropertyScopeOutput
    var frames = caGet(d, kAudioDevicePropertyLatency, scope: out, UInt32(0))
        + caGet(d, kAudioDevicePropertySafetyOffset, scope: out, UInt32(0))
    if let s = caList(d, kAudioDevicePropertyStreams, scope: out).first {
        frames += caGet(s, kAudioStreamPropertyLatency, UInt32(0))
    }
    let sr = caGet(d, kAudioDevicePropertyNominalSampleRate, Float64(44100))
    return sr > 0 ? Double(frames) / sr : nil
}

func defaultOutputIsAirPlay() -> Bool {
    let id: AudioObjectID = caGet(systemObject, kAudioHardwarePropertyDefaultOutputDevice, AudioObjectID(0))
    return caGet(id, kAudioDevicePropertyTransportType, UInt32(0)) == kAudioDeviceTransportTypeAirPlay
}

// MARK: - Volume

private let volumeAddress = AudioObjectPropertyAddress(mSelector: kAudioHardwareServiceDeviceProperty_VirtualMainVolume,
                                                 mScope: kAudioObjectPropertyScopeOutput,
                                                 mElement: kAudioObjectPropertyElementMain)

func getVolume(_ id: AudioObjectID?) -> Double? {
    var volAddr = volumeAddress
    guard let id else { return nil }
    var v: Float32 = 0
    var size = UInt32(4)
    return AudioObjectGetPropertyData(id, &volAddr, 0, nil, &size, &v) == noErr ? Double(v) : nil
}

func setVolume(_ id: AudioObjectID?, _ v: Double) {
    var volAddr = volumeAddress
    guard let id else { return }
    var f = Float32(max(0, min(1, v)))
    AudioObjectSetPropertyData(id, &volAddr, 0, nil, 4, &f)
}

// MARK: - Processes

func processObject(pid: pid_t) -> AudioObjectID {
    var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyTranslatePIDToProcessObject,
                                          mScope: kAudioObjectPropertyScopeGlobal,
                                          mElement: kAudioObjectPropertyElementMain)
    var pid = pid
    var obj = AudioObjectID(kAudioObjectUnknown)
    var size = UInt32(MemoryLayout<AudioObjectID>.size)
    AudioObjectGetPropertyData(systemObject, &addr, UInt32(MemoryLayout<pid_t>.size), &pid, &size, &obj)
    return obj
}

// MARK: - Host time

let hostTicksPerSecond: Double = {
    var tb = mach_timebase_info_data_t()
    mach_timebase_info(&tb)
    return 1e9 * Double(tb.denom) / Double(tb.numer)
}()

func hostSeconds(_ h: UInt64) -> Double { Double(h) / hostTicksPerSecond }

// A discovered speaker may belong to another application. Only expose hardware
// control for a writable AirPlay endpoint used by this player or our own process.
func playerSpeaker(_ uid: String?) -> AudioObjectID? {
    let own = processObject(pid:getpid())
    var ids = Set<AudioObjectID>()
    if own != kAudioObjectUnknown {
        ids.formUnion(caList(own,kAudioProcessPropertyDevices,scope:kAudioObjectPropertyScopeOutput))
    }
    if let uid, !uid.isEmpty, let id = deviceID(uid:uid) { ids.insert(id) }
    let air = ids.filter { caGet($0,kAudioDevicePropertyTransportType,UInt32(0)) == kAudioDeviceTransportTypeAirPlay }
    guard air.count == 1, let id = air.first else { return nil }
    var addr = volumeAddress
    var writable: DarwinBoolean = false
    guard AudioObjectIsPropertySettable(id,&addr,&writable) == noErr, writable.boolValue else { return nil }
    return id
}
