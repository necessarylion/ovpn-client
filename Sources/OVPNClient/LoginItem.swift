import AppKit
import ServiceManagement

/// The "Open at Login" toggle, backed by `SMAppService`.
enum LoginItem {
    static var isEnabled: Bool {
        SMAppService.mainApp.status == .enabled
    }

    @MainActor
    static func setEnabled(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            // launchd only trusts a bundle it can identify by a stable path and signature.
            // This app is ad-hoc signed, so registering fails when it is run from a build
            // folder or a disk image — a bad toggle is not worth taking the app down for.
            presentFailure(whileEnabling: enabled, error: error)
        }
    }

    @MainActor
    private static func presentFailure(whileEnabling enabling: Bool, error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = enabling
            ? "Could not turn on Open at Login"
            : "Could not turn off Open at Login"
        alert.informativeText = """
        macOS only allows this for an app installed in /Applications and launched from there. \
        Move OVPN Client to your Applications folder, open it again, then try once more.

        (\(error.localizedDescription))
        """
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
