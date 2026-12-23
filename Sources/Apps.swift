import AppKit
import CoreAudio
import Darwin

// Which apps make sound, and which of them to mirror.
//
// Core Audio reports *processes*. Many apps play from helper processes with their own bundle
// IDs (Chrome → "com.google.Chrome.helper", Spotify → "com.spotify.client.helper"), so every
// process is attributed to the outermost .app bundle it runs from.

struct AudioProcess {
    let object: AudioObjectID
    let pid: pid_t
    let bundleID: String        // the process's own bundle ID (may be a helper's)
    let appID: String           // bundle ID of the app it belongs to
    let playing: Bool
}

struct AudioApp: Identifiable, Hashable {
    let id: String              // bundle ID
    let name: String
    let playing: Bool
}

private var appIDCache: [String: (id: String, name: String)] = [:]   // by .app path

/// Bundle ID and display name of the outermost .app containing `pid`.
private func owningApp(pid: pid_t) -> (id: String, name: String)? {
    var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
    guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
    let path = String(cString: buf)
    guard let r = path.range(of: ".app/") else { return nil }
    let appPath = String(path[..<r.lowerBound]) + ".app"
    if let hit = appIDCache[appPath] { return hit }
    guard let id = Bundle(path: appPath)?.bundleIdentifier else { return nil }
    let name = FileManager.default.displayName(atPath: appPath).replacingOccurrences(of: ".app", with: "")
    appIDCache[appPath] = (id, name)
    return (id, name)
}

private var nameByID: [String: String] = [:]

// Resolve saved rules even when Launch Services has no registration yet.
private let installedApps: [String: URL] = {
    var urls: [String: URL] = [:]
    for folder in FileManager.default.urls(for: .applicationDirectory, in: [.localDomainMask, .userDomainMask]) {
        let items = try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)
        for url in items ?? [] where url.pathExtension == "app" {
            if let id = Bundle(url: url)?.bundleIdentifier { urls[id] = url }
        }
    }
    return urls
}()

func appURL(_ id: String) -> URL? {
    NSWorkspace.shared.urlForApplication(withBundleIdentifier: id) ?? installedApps[id]
}

func appName(_ bundleID: String) -> String {
    if let n = nameByID[bundleID] { return n }
    if let url = appURL(bundleID) {
        return FileManager.default.displayName(atPath: url.path).replacingOccurrences(of: ".app", with: "")
    }
    return bundleID
}

/// Every process with an audio client, attributed to its app. Excludes AirSync itself.
func audioProcesses() -> [AudioProcess] {
    let me = getpid()
    let ownID = Bundle.main.bundleIdentifier ?? ""
    return caList(systemObject, kAudioHardwarePropertyProcessObjectList).compactMap { obj in
        let pid: pid_t = caGet(obj, kAudioProcessPropertyPID, pid_t(0))
        guard pid > 0, pid != me else { return nil }
        let bundle = caString(obj, kAudioProcessPropertyBundleID)
        let owner = owningApp(pid: pid)
        let appID = owner?.id ?? bundle
        guard !appID.isEmpty, appID != ownID else { return nil }   // also skips our chirp helper
        if let owner { nameByID[owner.id] = owner.name }
        let playing = caGet(obj, kAudioProcessPropertyIsRunningOutput, UInt32(0)) != 0
        return AudioProcess(object: obj, pid: pid, bundleID: bundle.isEmpty ? appID : bundle,
                            appID: appID, playing: playing)
    }
}

/// Apps worth offering in the menu: regular (Dock) apps that have audio, plus `selected`.
func audioApps(selected: Set<String>) -> [AudioApp] {
    let regular = Set(NSWorkspace.shared.runningApplications
        .filter { $0.activationPolicy == .regular }.compactMap(\.bundleIdentifier))
    var playing: [String: Bool] = [:]
    for p in audioProcesses() where regular.contains(p.appID) || selected.contains(p.appID) {
        playing[p.appID] = (playing[p.appID] ?? false) || p.playing
    }
    for id in selected where playing[id] == nil { playing[id] = false }
    return playing.map { AudioApp(id: $0.key, name: appName($0.key), playing: $0.value) }
        .sorted { a, b in
            let sa = selected.contains(a.id), sb = selected.contains(b.id)
            if sa != sb { return sa }
            if a.playing != b.playing { return a.playing }
            return a.name.localizedCaseInsensitiveCompare(b.name) == .orderedAscending
        }
}
