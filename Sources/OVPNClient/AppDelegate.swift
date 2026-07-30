import AppKit
import OVPNShared
import UniformTypeIdentifiers

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    private let state = AppState()
    private var menuBar: MenuBarController?
    private var serversWindow: ServersWindowController?
    private var logWindow: LogWindowController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Menu bar only: no Dock icon, no main window on launch.
        NSApp.setActivationPolicy(.accessory)

        let menuBar = MenuBarController(state: state)
        menuBar.onShowServers = { [weak self] in self?.showServersWindow() }
        menuBar.onShowLog = { [weak self] in self?.showLogWindow() }
        menuBar.onAddProfile = { [weak self] in self?.presentOpenPanel() }
        self.menuBar = menuBar

        state.start()
        Notifier.requestAuthorizationIfNeeded()

        // With nothing set up yet the menu bar icon alone is too subtle a starting point,
        // so open the window that explains where to drop a profile.
        if state.store.profiles.isEmpty {
            showServersWindow()
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        true
    }

    /// Leaving a tunnel up with no UI to control it is worse than closing it, so tear it
    /// down on the way out and give the helper a moment to remove its routes and DNS.
    func applicationWillTerminate(_ notification: Notification) {
        guard state.status.state != .disconnected else { return }
        state.disconnect()
        let deadline = Date().addingTimeInterval(3)
        while state.status.state != .disconnected, Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))
        }
    }

    // MARK: - Opening .ovpn files

    func application(_ application: NSApplication, open urls: [URL]) {
        state.importProfiles(from: urls)
        showServersWindow()
    }

    private func presentOpenPanel() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        panel.canChooseFiles = true
        panel.message = "Choose one or more OpenVPN profiles to add."
        panel.prompt = "Add"
        if let ovpn = UTType(filenameExtension: "ovpn") {
            panel.allowedContentTypes = [ovpn, .text, .data]
        }
        panel.allowsOtherFileTypes = true

        NSApp.activate(ignoringOtherApps: true)
        guard panel.runModal() == .OK else { return }
        state.importProfiles(from: panel.urls)
        showServersWindow()
    }

    // MARK: - Windows

    private func showServersWindow() {
        if serversWindow == nil {
            serversWindow = ServersWindowController(state: state)
        }
        serversWindow?.show()
    }

    private func showLogWindow() {
        if logWindow == nil {
            logWindow = LogWindowController(state: state)
        }
        logWindow?.show()
    }
}
