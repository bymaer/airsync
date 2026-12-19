import SwiftUI
import AppKit
import ServiceManagement

struct MenuView: View {
    @ObservedObject var engine: Engine
    @AppStorage("showAdvanced") private var showAdvanced = false
    @AppStorage("showInMenuBar") private var showInMenuBar = true
    @State private var openAtLogin = SMAppService.mainApp.status == .enabled

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
            Divider()
            volumes
            syncButton
            Divider()
            advanced
            Divider()
            HStack {
                Spacer()
                Button("Quit AirSync") { engine.enabled = false; NSApp.terminate(nil) }
                    .buttonStyle(.plain).font(.caption).foregroundStyle(.secondary)
            }
        }
        .padding(14)
        .frame(width: 280)
        .onAppear { engine.devices = outputDevices(); engine.refreshVolumes() }
    }

    // MARK: Sections

    private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("AirSync").font(.headline)
                Spacer()
                Toggle("", isOn: $engine.enabled).toggleStyle(.switch).labelsHidden()
            }
            HStack(spacing: 6) {
                Circle()
                    .fill(engine.renderer != nil && engine.level > 0.001 ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 7, height: 7)
                Text(engine.status).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if engine.enabled && !defaultOutputIsAirPlay() {
                Button("Open Sound Settings") {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.Sound-Settings.extension")!)
                }
                .controlSize(.small)
            }
        }
    }

    private var volumes: some View {
        VStack(spacing: 8) {
            volumeRow("laptopcomputer", get: { engine.macVolume }, set: engine.setMacVolume)
            volumeRow("homepod.fill", get: { engine.homeVolume }, set: engine.setHomeVolume)
                .disabled(!engine.hasAirPlay)
        }
    }

    private func volumeRow(_ icon: String, get: @escaping () -> Double, set: @escaping (Double) -> Void) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon).frame(width: 20).foregroundStyle(.secondary)
            Slider(value: Binding(get: get, set: set), in: 0...1)
        }
    }

    private var syncButton: some View {
        Button {
            engine.calibrate()
        } label: {
            HStack {
                if engine.calibrating { ProgressView().controlSize(.small) }
                Text(engine.calibrating ? "Listening…" : "Sync")
            }
            .frame(maxWidth: .infinity)
        }
        .controlSize(.large)
        .disabled(!engine.enabled || engine.renderer == nil || engine.calibrating)
        .help("Plays a few quiet high-pitched chirps and listens with the microphone for a few seconds to line up the Mac and the HomePod. The microphone is only used here, and only after you allow it.")
    }

    private var advanced: some View {
        DisclosureGroup(isExpanded: $showAdvanced) {
            VStack(alignment: .leading, spacing: 10) {
                mirrorSection
                Divider()
                HStack {
                    Text("Delay")
                    Spacer()
                    TextField("", value: delayBinding, format: .number.grouping(.never))
                        .multilineTextAlignment(.trailing)
                        .frame(width: 56)
                    Text(verbatim: "ms").foregroundStyle(.secondary)
                    Stepper("", value: delayBinding, in: 0...5000, step: 1).labelsHidden()
                }
                Picker("Output", selection: $engine.deviceUID) {
                    ForEach(engine.devices) { Text($0.name).tag($0.uid) }
                }
                Divider()
                Toggle("Open at login", isOn: Binding(get: { openAtLogin }, set: setOpenAtLogin))
                VStack(alignment: .leading, spacing: 2) {
                    Toggle("Show in menu bar", isOn: $showInMenuBar)
                    Text("Hidden? Open AirSync again to bring the icon back.")
                        .font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.top, 8)
            .font(.callout)
        } label: {
            Text("Advanced").font(.callout)
                .contentShape(Rectangle())
                .onTapGesture { withAnimation { showAdvanced.toggle() } }
        }
    }

    /// Which apps play on both speakers.
    private var mirrorSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Play on HomePod and Mac").font(.caption).foregroundStyle(.secondary)
            Toggle("All apps", isOn: $engine.mirrorAll)
            if !engine.mirrorAll {
                ForEach(engine.apps) { app in
                    Toggle(isOn: Binding(get: { engine.mirrorApps.contains(app.id) },
                                         set: { engine.setMirrored(app.id, $0) })) {
                        HStack(spacing: 6) {
                            Image(nsImage: appIcon(app.id)).resizable().frame(width: 16, height: 16)
                            Text(app.name).lineLimit(1)
                            if app.playing {
                                Image(systemName: "speaker.wave.2.fill")
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
                Toggle("Other apps: Mac only", isOn: $engine.othersOnMac)
                    .help("Apps that are not ticked above are taken off the HomePod and played on the Mac. Off: they play on the HomePod only.")
                Toggle("Keep video in sync", isOn: $engine.othersSync)
                    .disabled(!engine.othersOnMac)
                    .help("Video players hold the picture back by the AirPlay latency, so those apps are delayed by the same ~2 s on the Mac. Turn off for games and calls.")
            }
        }
        .onAppear { engine.refreshApps() }
        .onReceive(Timer.publish(every: 2, on: .main, in: .common).autoconnect()) { _ in engine.refreshApps() }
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
                set: { engine.delayMs = Double(min(5000, max(0, $0))) })
    }
}

private var previewWindow: NSWindow?
private var iconCache: [String: NSImage] = [:]

func appIcon(_ bundleID: String) -> NSImage {
    if let i = iconCache[bundleID] { return i }
    let icon = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
        .map { NSWorkspace.shared.icon(forFile: $0.path) }
        ?? NSImage(systemSymbolName: "app", accessibilityDescription: nil)!
    iconCache[bundleID] = icon
    return icon
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    /// Opening AirSync again while it runs (Spotlight, Finder, Dock) brings a hidden icon back.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        UserDefaults.standard.set(true, forKey: "showInMenuBar")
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
        DispatchQueue.main.async { e.enabled = true }   // start on launch
        if let i = args.firstIndex(of: "--monitor") {
            let interval = i + 1 < args.count ? Double(args[i + 1]) ?? 30 : 30
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) { e.monitor(interval: interval) }
        }
        if args.contains("--preview") {
            // Debug: show the menu in a normal window (for screenshots).
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
                let w = NSWindow(contentRect: .zero, styleMask: [.titled], backing: .buffered, defer: false)
                w.contentView = NSHostingView(rootView: MenuView(engine: e))
                w.title = "AirSync preview"
                w.setContentSize(w.contentView!.fittingSize)
                w.center(); w.orderFrontRegardless()
                previewWindow = w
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
            Image(systemName: engine.enabled ? "hifispeaker.2.fill" : "hifispeaker.2")
        }
        .menuBarExtraStyle(.window)
    }
}
