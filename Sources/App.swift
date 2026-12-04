import SwiftUI
import AppKit
import Sparkle

@main
struct LamportBuildApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate
    @StateObject private var store = Store()
    init() { Theme.registerFonts() }
    var body: some Scene {
        WindowGroup {
            Desk()
                .environmentObject(store)
                .environmentObject(store.engine)
                .frame(minWidth: 960, minHeight: 600)
                .preferredColorScheme(.dark)
                .background(WindowSetup())
                .task { delegate.store = store; await store.boot() }
        }
        .windowStyle(.hiddenTitleBar)
        .windowResizability(.contentMinSize)
        .defaultSize(width: 1440, height: 900)
        .commands {
            CommandGroup(after: .appInfo) { CheckForUpdates(updater: delegate.updates.updater) }
            DeskCommands(store: store)
        }
        Settings { SettingsView().environmentObject(store) }
    }
}

struct DeskCommands: Commands {
    @ObservedObject var store: Store
    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            Button("New Session") { store.newSession() }.keyboardShortcut("n")
            Button("Open Folder…") { store.pickFolder() }.keyboardShortcut("o")
            Divider()
            Button("Commands…") { store.palette.toggle() }.keyboardShortcut("k")
            Button("Connectors, Agents and Memory…") { store.customize = store.customize == nil ? .connectors : nil }.keyboardShortcut(",", modifiers: [.command, .shift])
        }
        CommandMenu("Session") {
            Button("Stop") { store.stop() }.keyboardShortcut(".").disabled(!store.isBusy)
            Button("Compact Context") { store.compact() }.disabled(store.current == nil)
            Button("Fork Session") { if let r = store.currentRow { store.fork(r) } }.disabled(store.current == nil)
            Divider()
            ForEach(Mode.allCases) { m in Button(m.title) { store.mode = m }.keyboardShortcut(KeyEquivalent(Character("\(Mode.allCases.firstIndex(of: m)! + 1)")), modifiers: [.command, .shift]) }
        }
        CommandMenu("View") {
            Button(store.sidebar ? "Hide Sidebar" : "Show Sidebar") { store.sidebar.toggle() }.keyboardShortcut("\\", modifiers: [.command])
            Button(store.sideOpen ? "Hide Side Panel" : "Show Side Panel") { store.sideOpen.toggle() }.keyboardShortcut("b", modifiers: [.command, .option])
            Divider()
            Button("Diff") { store.sideOpen = true; store.sideTab = .diff }.keyboardShortcut("d", modifiers: [.command, .shift])
            Button("Files") { store.sideOpen = true; store.sideTab = .files }.keyboardShortcut("e", modifiers: [.command, .shift])
            Button("Terminal") { store.sideOpen = true; store.sideTab = .terminal }.keyboardShortcut("j", modifiers: [.command])
            Button("Preview") { store.sideOpen = true; store.sideTab = .preview }.keyboardShortcut("p", modifiers: [.command, .shift])
            Button("Pull Request") { store.sideOpen = true; store.sideTab = .pr }.keyboardShortcut("g", modifiers: [.command, .shift])
            Divider()
            Button("Reload Preview") { if let d = store.directory { store.pages[d]?.reload() } }.keyboardShortcut("r", modifiers: [.command]).disabled(store.directory.flatMap { store.pages[$0]?.url } == nil)
        }
        CommandGroup(replacing: .help) {
            Button("Keyboard Shortcuts") { store.shortcuts = true }.keyboardShortcut("/", modifiers: [.command])
            Button("Lamport Build on GitHub") { NSWorkspace.shared.open(URL(string: "https://github.com/Lamport-Robotics/lamport-build")!) }
            Button("Show Log File") { NSWorkspace.shared.activateFileViewerSelecting([Log.file]) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    var store: Store?
    /// updates come from lamport.si/mac/appcast.xml, signed with our update key; checked once a day
    let updates = SPUStandardUpdaterController(startingUpdater: true, updaterDelegate: nil, userDriverDelegate: nil)
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
    func applicationDidBecomeActive(_ notification: Notification) { NSApp.dockTile.badgeLabel = nil }
    private var signals: [DispatchSourceSignal] = []
    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.write("launch \(Bundle.main.infoDictionary?["CFBundleShortVersionString"] ?? "")")
        // a kill or a logout must take the engine down with the app, not leave it listening
        for sig in [SIGTERM, SIGINT, SIGHUP] {
            signal(sig, SIG_IGN)
            let src = DispatchSource.makeSignalSource(signal: sig, queue: .main)
            src.setEventHandler { [weak self] in MainActor.assumeIsolated { self?.store?.engine.stop() }; exit(0) }
            src.resume()
            signals.append(src)
        }
    }
    /// a folder dropped on the dock icon opens as a project
    func application(_ application: NSApplication, open urls: [URL]) {
        for u in urls {
            var isDir: ObjCBool = false
            guard FileManager.default.fileExists(atPath: u.path, isDirectory: &isDir), isDir.boolValue else { continue }
            MainActor.assumeIsolated { store?.addProject(u.path); store?.newSession(in: u.path) }
        }
    }
    func applicationWillTerminate(_ notification: Notification) { MainActor.assumeIsolated { store?.engine.stop() } }
}

/// "Check for Updates…" in the app menu, greyed out while a check is already running
struct CheckForUpdates: View {
    @ObservedObject private var model: CanCheck
    private let updater: SPUUpdater
    init(updater: SPUUpdater) { self.updater = updater; model = CanCheck(updater) }
    var body: some View { Button("Check for Updates…") { updater.checkForUpdates() }.disabled(!model.ready) }

    final class CanCheck: ObservableObject {
        @Published var ready = false
        init(_ updater: SPUUpdater) { updater.publisher(for: \.canCheckForUpdates).assign(to: &$ready) }
    }
}

/// our dark window: transparent title bar, traffic lights over the sidebar, draggable by its background
struct WindowSetup: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView {
        let v = NSView()
        DispatchQueue.main.async {
            guard let w = v.window else { return }
            w.titlebarAppearsTransparent = true
            w.titleVisibility = .hidden
            w.isMovableByWindowBackground = false
            w.backgroundColor = NSColor(Theme.bg)
            w.styleMask.insert(.fullSizeContentView)
        }
        return v
    }
    func updateNSView(_ nsView: NSView, context: Context) {}
}
