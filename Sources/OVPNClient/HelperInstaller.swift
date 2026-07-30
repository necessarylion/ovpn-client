import Foundation
import OVPNShared

/// Installs the privileged helper as a launchd daemon, asking for an admin password once.
///
/// This deliberately avoids `SMAppService.daemon`, which would require a Developer ID
/// signature. Instead the app stages its bundled payload into a root-owned directory and
/// bootstraps a plain LaunchDaemon — one authorisation, then the helper is always running
/// and connecting needs no further prompts.
enum HelperInstaller {

    enum InstallError: LocalizedError {
        case payloadMissing(String)
        case cancelled
        case scriptFailed(String)

        var errorDescription: String? {
            switch self {
            case .payloadMissing(let path):
                return "The app bundle is incomplete — \(path) is missing. Rebuild the app with Scripts/build-app.sh."
            case .cancelled:
                return "Installation was cancelled."
            case .scriptFailed(let message):
                return "The helper could not be installed:\n\n\(message)"
            }
        }
    }

    /// `Contents/Helpers` inside the app bundle: ovpnhelper, openvpn and openvpn's dylibs.
    static var payloadDirectory: URL? {
        Bundle.main.bundleURL
            .appendingPathComponent("Contents/Helpers", isDirectory: true)
    }

    static func payloadIsPresent() -> Bool {
        guard let payloadDirectory else { return false }
        let manager = FileManager.default
        return manager.fileExists(atPath: payloadDirectory.appendingPathComponent("ovpnhelper").path)
            && manager.fileExists(atPath: payloadDirectory.appendingPathComponent("openvpn").path)
    }

    static func installedVersion() -> Int? {
        guard let text = try? String(contentsOfFile: HelperConstants.versionFilePath, encoding: .utf8)
        else { return nil }
        return Int(text.trimmingCharacters(in: .whitespacesAndNewlines))
    }

    /// Runs the install script with one administrator authorisation. Blocking, so call it
    /// off the main thread.
    static func install() throws {
        guard let payloadDirectory, payloadIsPresent() else {
            throw InstallError.payloadMissing("Contents/Helpers/ovpnhelper")
        }

        let script = makeInstallScript(payload: payloadDirectory.path)
        try runWithAdministratorPrivileges(script: script)
    }

    static func uninstall() throws {
        try runWithAdministratorPrivileges(script: makeUninstallScript())
    }

    // MARK: - Scripts

    private static func makeInstallScript(payload: String) -> String {
        let root = HelperConstants.installRoot
        let plist = HelperConstants.launchDaemonPlist

        // `set -e` so a failed copy cannot leave a half-installed daemon behind, and every
        // path is quoted because the install root contains a space.
        return """
        #!/bin/sh
        set -e

        ROOT="\(root)"
        PAYLOAD="\(payload)"
        PLIST="\(plist)"
        LABEL="\(HelperConstants.label)"

        # Stop any previous helper before its files change underneath it.
        /bin/launchctl bootout "system/$LABEL" 2>/dev/null || true
        /bin/launchctl unload "$PLIST" 2>/dev/null || true

        /bin/rm -rf "$ROOT"
        /bin/mkdir -p "$ROOT"
        /usr/bin/ditto "$PAYLOAD" "$ROOT"
        /bin/echo "\(HelperConstants.version)" > "$ROOT/VERSION"

        # Root-owned and not writable by anyone else: the daemon runs these binaries as root,
        # so a writable path here would be a local privilege escalation.
        /usr/sbin/chown -R root:wheel "$ROOT"
        /bin/chmod -R go-w "$ROOT"
        /bin/chmod 755 "$ROOT" "$ROOT/ovpnhelper" "$ROOT/openvpn"
        /bin/chmod 644 "$ROOT/VERSION"

        /bin/cat > "$PLIST" <<'PLIST_EOF'
        \(launchDaemonPlistContents())
        PLIST_EOF

        /usr/sbin/chown root:wheel "$PLIST"
        /bin/chmod 644 "$PLIST"

        /bin/rm -f "\(HelperConstants.socketPath)"
        /bin/launchctl bootstrap system "$PLIST"

        # Give the daemon a moment to create its socket so the app connects immediately.
        n=0
        while [ ! -S "\(HelperConstants.socketPath)" ] && [ $n -lt 50 ]; do
          /bin/sleep 0.1
          n=$((n+1))
        done
        [ -S "\(HelperConstants.socketPath)" ] || { /bin/echo "helper did not start; see /var/log/ovpnclient-helper.log" >&2; exit 1; }
        """
    }

    private static func makeUninstallScript() -> String {
        """
        #!/bin/sh
        /bin/launchctl bootout "system/\(HelperConstants.label)" 2>/dev/null || true
        /bin/rm -f "\(HelperConstants.launchDaemonPlist)"
        /bin/rm -f "\(HelperConstants.socketPath)"
        /bin/rm -rf "\(HelperConstants.installRoot)"
        exit 0
        """
    }

    private static func launchDaemonPlistContents() -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0">
        <dict>
            <key>Label</key>
            <string>\(HelperConstants.label)</string>
            <key>ProgramArguments</key>
            <array>
                <string>\(HelperConstants.helperBinaryPath)</string>
            </array>
            <key>RunAtLoad</key>
            <true/>
            <key>KeepAlive</key>
            <true/>
            <key>ProcessType</key>
            <string>Interactive</string>
            <key>StandardErrorPath</key>
            <string>/var/log/ovpnclient-helper.log</string>
            <key>StandardOutPath</key>
            <string>/var/log/ovpnclient-helper.log</string>
        </dict>
        </plist>
        """
    }

    // MARK: - Authorisation

    /// Writes the script to the user's private temporary directory and runs it through
    /// AppleScript's `with administrator privileges`, which shows the standard macOS
    /// authentication dialog.
    private static func runWithAdministratorPrivileges(script: String) throws {
        let scriptURL = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("ovpnclient-install-\(UUID().uuidString).sh")

        try Data(script.utf8).write(to: scriptURL, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: scriptURL.path)
        defer { try? FileManager.default.removeItem(at: scriptURL) }

        let appleScript = """
        do shell script "/bin/sh " & quoted form of "\(scriptURL.path)" with administrator privileges
        """

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = ["-e", appleScript]

        let errorPipe = Pipe()
        process.standardError = errorPipe
        process.standardOutput = Pipe()

        try process.run()
        let errorData = errorPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        guard process.terminationStatus != 0 else { return }

        let message = String(decoding: errorData, as: UTF8.self)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        // -128 is AppleScript's "user cancelled".
        if message.contains("-128") || message.localizedCaseInsensitiveContains("User cancelled") {
            throw InstallError.cancelled
        }
        throw InstallError.scriptFailed(message.isEmpty ? "Unknown error." : message)
    }
}
