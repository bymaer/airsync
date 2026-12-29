import SwiftUI
import AppKit
import ServiceManagement
import UniformTypeIdentifiers

// The standalone window stays allocated when closed. Ignore its refresh timer
// while hidden, minimized or fully covered, including when only the menu is open.
private final class PanelLocation {
    weak var view: NSView?
    var visible: Bool { view?.window?.occlusionState.contains(.visible) == true }
}
private struct PanelAnchor: NSViewRepresentable {
    let location: PanelLocation
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        location.view = v
        return v
    }
    func updateNSView(_ v:NSView,context:Context) { location.view = v }
}

struct MenuView: View {
    @ObservedObject var engine: Engine
    @Environment(\.openSettings) private var openSettings
    @State private var confirmSync = false
    @State private var sliding = false
    @State private var location = PanelLocation()
    @State private var displayedQueue = 0

    private var synced: Bool { engine.status.hasPrefix("In sync") }
    private var active: Bool { engine.enabled && engine.renderer != nil && !engine.calibrating }
    private var state: String {
        if !engine.enabled { return "Off" }
        if engine.reconnecting { return "Switching…" }
        if engine.status == "Waiting for audio" && engine.routing.fallback == .remote && engine.routing.overrides.isEmpty { return "AirPlay only" }
        if engine.calibrating { return "Listening…" }
        if engine.direct {
            if !engine.sending && engine.status != "Ready" { return "Check setup" }
            return synced && engine.directState.hasAudio ? "In sync" : engine.directState.title
        }
        if synced { return "In sync" }
        if !engine.airSelected { return "No AirPlay" }
        if !active { return "Waiting" }
        return engine.level > 0.001 ? "Playing" : "Ready"
    }

    private var indicator: Color {
        if !active { return .secondary }
        if !engine.direct { return engine.level > 0.001 ? .green : .secondary }
        switch engine.directState {
        case .receiving: return .green
        case .noSignal, .checking, .recovering: return .orange
        default: return .secondary
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 10) {
                Text("AirSync").font(.system(size: 19, weight: .bold))
                Spacer()
                HStack(spacing: 6) {
                    if engine.directState.startingCapture || engine.reconnecting {
                        ProgressView().controlSize(.small)
                    } else {
                        Circle().fill(indicator).frame(width: 7, height: 7)
                    }
                    Text(state).font(.system(size: 13, weight: .medium))
                }.accessibilityElement(children:.combine)
                Toggle("Enable AirSync", isOn: $engine.enabled).labelsHidden().toggleStyle(.switch).tint(.blue)
            }
            if !engine.direct && engine.enabled && !engine.airSelected {
                Button("Choose an AirPlay speaker in Sound…") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!)
                }.buttonStyle(.link)
            } else if !["Off", "Ready", "In sync", "Mac only", "AirPlay only"].contains(engine.status) {
                Text(engine.status).font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            volume(localSymbol, engine.localName, engine.hasLocalVolume, { engine.macVolume }, engine.setMacVolume)
            if engine.direct {
                directControls
            } else {
                volume("homepod", engine.remoteName, engine.hasAirPlay, { engine.homeVolume }, engine.setHomeVolume)
            }
            Button { confirmSync = true } label: {
                HStack {
                    if engine.calibrating { ProgressView().controlSize(.small) }
                    else { Image(systemName: "arrow.triangle.2.circlepath") }
                    Text(engine.calibrating ? "Listening…" : synced ? "Sync again" : "Sync")
                }.frame(maxWidth: .infinity)
            }.controlSize(.large).disabled(!active || engine.localOnly || (!engine.direct && !engine.airSelected))
                .alert("Calibrate both outputs?", isPresented:$confirmSync) {
                    Button("Cancel", role:.cancel) {}
                    Button("Play chirps") { engine.calibrate() }
                } message: {
                    Text(engine.direct ? "Remove headphones before starting. Keep both outputs low and near the microphone. High tones may be audible. Music fades down by 24 dB for up to 30 seconds, then returns automatically." : "Remove headphones before starting. Keep both outputs low and near the microphone. High tones may be audible.")
                }
                .help("Play short test chirps and listen with the microphone to align both speakers.")
            Divider()
            routing.disabled(engine.calibrating || engine.directState.startingCapture)
            Divider()
            HStack {
                Button {
                    NSApp.activate(ignoringOtherApps: true)
                    openSettings()
                } label: { Label("Settings…", systemImage: "gearshape") }
                .keyboardShortcut(",")
                Spacer()
                Button { showPanel(engine) } label: { Image(systemName:"macwindow") }
                    .help("Open in window").accessibilityLabel("Open in window")
                Button("Quit AirSync") { engine.enabled = false; NSApp.terminate(nil) }.keyboardShortcut("q")
            }.buttonStyle(.plain)
        }
        .padding(17).frame(width: 374)
        .background(PanelAnchor(location:location).allowsHitTesting(false))
        .onAppear { engine.devices = outputDevices(); refresh() }
        .onChange(of:engine.directState.startingCapture) { _,starting in
            if starting { displayedQueue = 0 }
            else if engine.sending { refresh() }
        }
        .onReceive(Timer.publish(every: 3, on: .main, in: .common).autoconnect()) { _ in if location.visible { refresh() } }
    }

    private var localSymbol: String {
        let name = engine.localName.lowercased()
        if name.contains("headphone") || name.contains("airpods") { return "headphones" }
        return name.contains("mac") ? "laptopcomputer" : "hifispeaker.2"
    }

    private var inputHint: String {
        guard engine.directState == .waiting else { return engine.directState.detail }
        let rules = engine.effective
        if rules.fallback == .local {
            let sources = rules.overrides.filter { $0.value != .local }
            if sources.count == 1, let id = sources.first?.key,
               let app = engine.apps.first(where:{ $0.id == id }), app.name.count <= 30 {
                return "Play audio in " + app.name + "."
            }
        }
        return "Play audio in an app set to AirPlay."
    }

    private var speakerControls: some View {
        VStack(spacing: 9) {
            HStack(spacing: 9) {
                AirPicker(player: engine.bridge.player)
                    .frame(width: 38, height: 36)
                    .disabled(!engine.enabled || engine.reconnecting || engine.calibrating || engine.directState.startingCapture)
                    .accessibilityLabel("AirPlay speaker and volume")
                    .help("Use the slider next to your selected speaker. Stop sending before switching speakers.")
                VStack(alignment: .leading, spacing: 2) {
                    Text("AirPlay").fontWeight(.semibold)
                    Text(!engine.enabled ? "Turn on AirSync first" : engine.sending ? "Check speaker & volume" : "Select a speaker, then Send")
                        .font(.caption).foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
                Button(engine.directState.startingCapture ? "Cancel" : engine.sending ? "Stop" : "Send") { engine.toggleSend() }
                    .buttonStyle(.borderedProminent)
                    .help(engine.sending ? "Disconnect and return audio to macOS" : "Send the selected apps to the checked AirPlay speaker")
                    .disabled(!engine.enabled || engine.reconnecting || engine.calibrating)
            }
            if engine.hasAirPlay {
                volume("homepod",engine.remoteName,true,{ engine.homeVolume },engine.setSpeakerVolume)
                    .disabled(engine.reconnecting || engine.calibrating)
            }
            HStack(spacing: 10) {
                Text("Bass Boost").font(.callout)
                Slider(value: $engine.bassDB, in: 0...6, step: 1)
                    .accessibilityLabel("AirPlay bass boost")
                Button(engine.bassDB == 0 ? "0 dB" : "+\(Int(engine.bassDB)) dB") {
                    engine.bassDB = 0
                }.buttonStyle(.plain).monospacedDigit().frame(width: 46)
                    .help("Reset bass boost to 0 dB")
            }.disabled(engine.calibrating)
                .help("Boost low frequencies on the AirPlay copy only. Peaks are limited automatically.")
            if engine.sending {
                Divider()
                HStack(spacing:8) {
                    if engine.calibrating {
                        Text("Calibration in progress")
                    } else if engine.directState.hasAudio {
                        Text(engine.formatLabel)
                            .help("Stereo PCM supplied to the player. AirPlay may convert it.")
                        Spacer()
                        Text(engine.directState.detail).monospacedDigit()
                            .help("Peak at the player input. Check speaker selection in the AirPlay menu.")
                    } else {
                        Text(inputHint)
                            .frame(maxWidth:.infinity,alignment:.leading)
                            .fixedSize(horizontal:false,vertical:true)
                        if engine.directState == .noSignal {
                            Button("Retry") { engine.retryCapture() }
                                .accessibilityLabel("Retry audio capture")
                                .help("Reconnect the selected apps without restarting the AirPlay player")
                                .controlSize(.small)
                        }
                    }
                }.font(.caption).foregroundStyle(.secondary).frame(minHeight:26)
            }
        }
        .padding(11)
        .background(.quaternary.opacity(0.55), in: RoundedRectangle(cornerRadius:12))
    }

    private var directControls: some View {
        VStack(spacing: 10) {
            speakerControls
            HStack {
                Text("Delay").fontWeight(.medium)
                if engine.estimated { Text("Auto").font(.caption).foregroundStyle(Color.accentColor).help("Estimated from the player buffer") }
                Spacer()
                if engine.receiver != "Default" { Text(engine.receiver).lineLimit(1).foregroundStyle(.secondary).font(.caption) }
                Stepper(value:$engine.delayMs, in:0...5800, step:1) { Text(verbatim:"\(Int(engine.delayMs.rounded())) ms") }
                    .monospacedDigit().fixedSize()
            }.disabled(engine.calibrating)
            HStack {
                Button("−250 ms") { engine.delayMs = max(0,engine.delayMs - 250) }
                    .help("Use if the Mac plays late")
                Spacer()
                if engine.sending && !engine.directState.startingCapture && displayedQueue > 0 {
                    Text(verbatim:String(format:"Queue %.2f s",Double(displayedQueue)/1000)).font(.caption).foregroundStyle(.secondary)
                        .help("Player queue only. Speaker latency is separate.")
                }
                Spacer()
                Button("+250 ms") { engine.delayMs = min(5800,engine.delayMs + 250) }
                    .help("Use if the HomePod plays late")
            }.controlSize(.small).disabled(engine.calibrating)
        }
    }

    private func refresh() {
        guard !sliding, !engine.directState.startingCapture else { return }
        if displayedQueue != engine.bufferMS { displayedQueue = engine.bufferMS }
        engine.refreshVolumes()
        engine.refreshApps()
    }

    private func volume(_ symbol: String, _ name: String, _ available: Bool,
                        _ get: @escaping () -> Double, _ set: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 12) {
            Image(systemName: symbol).font(.system(size: 21)).frame(width: 26)
            VStack(spacing: 3) {
                HStack {
                    Text(name).lineLimit(1).fontWeight(.medium).help(name)
                    Spacer()
                    Text(available ? get().formatted(.percent.precision(.fractionLength(0))) : "—")
                        .monospacedDigit().foregroundStyle(.secondary)
                }
                VolumeControl(value:get(),label:name,change:set,editing:{ sliding = $0 }).frame(height:20)
            }
        }.disabled(!available).opacity(available ? 1 : 0.55)
    }

    private var routing: some View {
        VStack(spacing: 4) {
            HStack {
                Text("Audio routing").foregroundStyle(.secondary).fontWeight(.medium)
                Spacer()
                if !engine.mirrorAll {
                    Button(action: addApp) { Image(systemName: "plus").frame(width: 22, height: 20) }
                        .buttonStyle(.plain).help("Add an application").accessibilityLabel("Add an application")
                }
                Menu {
                    Toggle("Play all apps on both", isOn: $engine.mirrorAll)
                } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("Routing options")
            }
            if engine.mirrorAll {
                HStack {
                    Label("All apps on both devices", systemImage: "speaker.wave.2")
                    Spacer()
                    Button("Customize") { engine.mirrorAll = false }
                }.frame(height: 32)
            } else {
                let rows = ForEach(engine.apps) { app in routeRow(app) }
                if engine.apps.count > 5 {
                    ScrollView { VStack(spacing: 4) { rows } }.frame(height: 156)
                } else { rows }
                routeRow(nil)
            }
        }
    }

    private func routeRow(_ app: AudioApp?) -> some View {
        let rules = engine.routing
        let route = app.map { rules.route($0.id) } ?? rules.fallback
        let name = app?.name ?? "Other apps"
        return HStack(spacing: 9) {
            if let app {
                Image(nsImage: appIcon(app.id)).resizable().frame(width: 21, height: 21)
            } else {
                Image(systemName: "square.grid.2x2.fill").font(.system(size: 16)).foregroundStyle(.secondary).frame(width: 21)
            }
            Text(name).lineLimit(1).help(name)
            if app?.playing == true { Image(systemName: "speaker.wave.2.fill").font(.caption2).foregroundStyle(.secondary) }
            Spacer(minLength: 0)
            Menu {
                ForEach(Route.allCases, id: \.self) { choice in
                    Button {
                        if let app {
                            guard rules.overrides[app.id] != choice else { return }
                            engine.routing.overrides[app.id] = choice
                        }
                        else if rules.fallback != choice { engine.routing.fallback = choice }
                    } label: {
                        if route == choice { Label(choice.rawValue, systemImage: "checkmark") }
                        else { Text(choice.rawValue) }
                    }
                }
                if let app, rules.overrides[app.id] != nil {
                    Divider()
                    Button("Use default (\(rules.fallback.rawValue))") {
                        engine.routing.overrides.removeValue(forKey: app.id)
                        engine.refreshApps()
                    }
                }
            } label: {
                HStack(spacing: 5) { Text(route.rawValue); Image(systemName: "chevron.down").font(.caption.bold()) }
                    .foregroundStyle(.secondary)
            }.menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize().accessibilityLabel("\(name): \(route.rawValue)")
        }.frame(height: 28)
    }

    private func addApp() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Play on both"
        NSApp.activate(ignoringOtherApps: true)
        panel.begin { response in
            guard response == .OK, let url = panel.url, let id = Bundle(url: url)?.bundleIdentifier,
                  id != Bundle.main.bundleIdentifier else { return }
            iconCache[id] = bundleIcon(url)
            if engine.routing.overrides[id] == nil { engine.routing.overrides[id] = .both }
            engine.refreshApps()
        }
    }
}

struct PreferencesView: View {
    @ObservedObject var engine: Engine
    @AppStorage("showInMenuBar") private var showInMenuBar = true
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        Form {
            Section("Audio") {
                Picker("Engine", selection:$engine.direct) {
                    Text("Direct AirPlay").tag(true)
                    Text("System AirPlay (0.3)").tag(false)
                }
                if engine.direct {
                    Picker("Player input", selection:$engine.pcmDepth) {
                        ForEach(PCMDepth.allCases, id: \.self) { depth in
                            Text("\(depth.rawValue)-bit").tag(depth)
                        }
                    }.pickerStyle(.segmented).disabled(engine.enabled)
                    Text(engine.enabled ? "Turn off AirSync to change bit depth." : "Stereo PCM before AirPlay. The receiver format may differ. Mac playback stays unchanged.")
                        .font(.caption).foregroundStyle(.secondary)
                    Toggle("Track AirPlay delay", isOn:$engine.autoDelay)
                    Text("Adjusts when the player queue changes by 80 ms or more. Fine-tune with ±250 ms or Sync. No microphone needed for the estimate.")
                        .font(.caption).foregroundStyle(.secondary)
                    TextField("Speaker profile", text:$engine.profile, prompt: Text("Default"))
                    Text("Use the speaker name to save a delay for this local output. Select the actual speaker in the AirPlay menu.")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                Picker("Local output", selection: $engine.deviceUID) {
                    if !engine.devices.contains(where: { $0.uid == engine.deviceUID }) {
                        Text("Unavailable").tag(engine.deviceUID)
                    }
                    ForEach(engine.devices) { Text($0.name).tag($0.uid) }
                }
                }
                HStack {
                    Text("Delay")
                    Spacer()
                    TextField("Delay", value: delayBinding, format: .number.grouping(.never))
                        .labelsHidden().multilineTextAlignment(.trailing).frame(width: 68)
                    Text("ms").foregroundStyle(.secondary)
                    Stepper("Delay", value: delayBinding, in: 0...(engine.direct ? 5800 : 5000)).labelsHidden()
                }
                if !engine.direct {
                Toggle("Keep video in sync for Mac-only apps", isOn: $engine.othersSync)
                    .help("Turn off for games and calls to avoid AirPlay latency.")
                }
            }.disabled(engine.calibrating)
            Section("General") {
                Toggle("Open at login", isOn: Binding(get: { openAtLogin }, set: setOpenAtLogin))
                Toggle("Show in menu bar", isOn: $showInMenuBar)
                if !showInMenuBar { Text("Reopen AirSync to restore the icon.").foregroundStyle(.secondary) }
            }
        }.formStyle(.grouped).frame(width: 420, height: 500)
            .onAppear { engine.devices = outputDevices(); openAtLogin = SMAppService.mainApp.status == .enabled }
            .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
                engine.devices = outputDevices()
                openAtLogin = SMAppService.mainApp.status == .enabled
            }
    }

    private func setOpenAtLogin(_ on: Bool) {
        do {
            if on { try SMAppService.mainApp.register() } else { try SMAppService.mainApp.unregister() }
        } catch {
            engine.debug("login item: \(error)")
        }
        openAtLogin = SMAppService.mainApp.status == .enabled
        if SMAppService.mainApp.status == .requiresApproval { SMAppService.openSystemSettingsLoginItems() }
    }

    private var delayBinding: Binding<Int> {
        Binding(get: { Int(engine.delayMs.rounded()) },
                set: { engine.delayMs = Double(min(engine.direct ? 5800 : 5000, max(0, $0))) })
    }
}

private var previewWindow: NSWindow?
private weak var currentEngine: Engine?
private func showPanel(_ e: Engine) {
    if previewWindow == nil {
        let w = NSWindow(contentRect:.zero,styleMask:[.titled,.closable,.miniaturizable],backing:.buffered,defer:false)
        let view = NSHostingView(rootView:MenuView(engine:e))
        w.contentView = view
        w.isReleasedWhenClosed = false
        w.title = "AirSync " + (Bundle.main.object(forInfoDictionaryKey:"CFBundleShortVersionString") as? String ?? "")
        w.setContentSize(view.fittingSize)
        w.center()
        previewWindow = w
    }
    previewWindow?.makeKeyAndOrderFront(nil)
    NSApp.activate(ignoringOtherApps:true)
}
private var iconCache: [String: NSImage] = [:]

private func bundleIcon(_ url: URL) -> NSImage {
    if let bundle = Bundle(url: url),
       let file = bundle.object(forInfoDictionaryKey: "CFBundleIconFile") as? String,
       let resource = bundle.url(forResource: (file as NSString).deletingPathExtension, withExtension: "icns"),
       let image = NSImage(contentsOf: resource) { return image }
    return NSWorkspace.shared.icon(forFile: url.path)
}

func appIcon(_ bundleID: String) -> NSImage {
    if let i = iconCache[bundleID] { return i }
    let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
    let icon = running?.icon ?? (running?.bundleURL ?? appURL(bundleID))
        .map(bundleIcon)
        ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil)!
    if iconCache.count >= 128 { iconCache.removeAll(keepingCapacity:true) }
    iconCache[bundleID] = icon
    return icon
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Opening AirSync again while it runs (Spotlight, Finder, Dock) brings a hidden icon back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        UserDefaults.standard.set(true, forKey: "showInMenuBar")
        if let e = currentEngine { showPanel(e) }
        return false
    }
}

@main
struct AirSyncApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @AppStorage("showInMenuBar") private var showInMenuBar = true

    init() {
        if CommandLine.arguments.contains("--chirp-player") { runChirpPlayer() }
    }

    @StateObject private var engine: Engine = {
        let e = Engine()
        let args = CommandLine.arguments
        NSWorkspace.shared.notificationCenter.addObserver(forName:NSWorkspace.willSleepNotification, object:nil, queue:.main) { [weak e] _ in
            if let e, e.direct { e.enabled = false }
        }
        if !e.direct || args.contains("--monitor") || args.contains("--calibrate") {
            DispatchQueue.main.async { e.enabled = true }
        }
        if let i = args.firstIndex(of: "--monitor") {
            let interval = i + 1 < args.count ? Double(args[i + 1]) ?? 30 : 30
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { e.monitor(interval: interval) }
        }
        currentEngine = e
        if args.contains("--preview") || !UserDefaults.standard.bool(forKey:"seenPanel0412") {
            DispatchQueue.main.async {
                showPanel(e)
                UserDefaults.standard.set(true,forKey:"seenPanel0412")
            }
        }
        if args.contains("--register-login-item") {
            try? SMAppService.mainApp.register()
            e.debug("login item status: \(SMAppService.mainApp.status.rawValue)")
        }
        if args.contains("--calibrate") { DispatchQueue.main.asyncAfter(deadline: .now() + 2) { e.calibrate() } }
        return e
    }()

    var body: some Scene {
        MenuBarExtra(isInserted: $showInMenuBar) {
            MenuView(engine: engine)
        } label: {
            Image(systemName: engine.enabled ? "waveform" : "waveform.slash")
        }
        .menuBarExtraStyle(.window)
        Settings { PreferencesView(engine: engine) }
    }
}
