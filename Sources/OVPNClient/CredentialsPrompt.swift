import AppKit
import OVPNShared

/// Asks for the username, password and (when the server sends a static challenge) a one-time
/// code, in a single modal sheet driven from the helper's `needCredentials` event.
enum CredentialsPrompt {

    struct Answer {
        var username: String?
        var password: String
        var challengeResponse: String?
        var savePassword: Bool
    }

    /// Returns nil when the user cancels.
    @MainActor
    static func run(
        request: CredentialRequest,
        suggestedUsername: String?,
        canSavePassword: Bool
    ) -> Answer? {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = request.kind == .privateKey
            ? "Private key password for \(request.profileName)"
            : "Sign in to \(request.profileName)"

        var informative: [String] = []
        if let message = request.message { informative.append(message) }
        if request.kind == .privateKey {
            informative.append("This profile's client key is encrypted.")
        }
        alert.informativeText = informative.joined(separator: "\n")

        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Cancel")

        let usernameField = NSTextField(string: suggestedUsername ?? "")
        usernameField.placeholderString = "Username"
        let passwordField = NSSecureTextField()
        passwordField.placeholderString = "Password"
        let challengeField = request.echoChallenge ? NSTextField() : NSSecureTextField()
        challengeField.placeholderString = "Code"
        let saveCheckbox = NSButton(checkboxWithTitle: "Remember password in my Keychain", target: nil, action: nil)
        saveCheckbox.state = .on

        var rows: [(String, NSView)] = []
        if request.kind == .userPassword {
            rows.append(("Username", usernameField))
        }
        rows.append(("Password", passwordField))
        if let challengeText = request.challengeText {
            challengeField.toolTip = challengeText
            rows.append((challengeText.trimmingCharacters(in: .whitespacesAndNewlines), challengeField))
        }

        let grid = NSGridView(numberOfColumns: 2, rows: 0)
        grid.rowSpacing = 8
        grid.columnSpacing = 8
        for (label, field) in rows {
            let labelView = NSTextField(labelWithString: label)
            labelView.alignment = .right
            labelView.lineBreakMode = .byTruncatingTail
            labelView.preferredMaxLayoutWidth = 120
            field.translatesAutoresizingMenuItemIntoConstraints()
            grid.addRow(with: [labelView, field])
        }
        if canSavePassword {
            grid.addRow(with: [NSGridCell.emptyContentView, saveCheckbox])
        }
        grid.column(at: 0).width = 90
        grid.translatesAutoresizingMaskIntoConstraints = false

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 0))
        container.addSubview(grid)
        NSLayoutConstraint.activate([
            grid.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            grid.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            grid.topAnchor.constraint(equalTo: container.topAnchor),
            grid.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
        container.frame.size = NSSize(width: 340, height: grid.fittingSize.height)
        alert.accessoryView = container

        // Without this the sheet can open behind whatever the user was doing, since the app
        // has no Dock icon to click.
        NSApp.activate(ignoringOtherApps: true)
        alert.window.initialFirstResponder = request.kind == .userPassword && (suggestedUsername ?? "").isEmpty
            ? usernameField
            : passwordField

        guard alert.runModal() == .alertFirstButtonReturn else { return nil }

        let challenge = request.challengeText == nil ? nil : challengeField.stringValue
        return Answer(
            username: request.kind == .userPassword ? usernameField.stringValue : nil,
            password: passwordField.stringValue,
            challengeResponse: challenge,
            savePassword: canSavePassword && saveCheckbox.state == .on
        )
    }
}

private extension NSView {
    /// Text fields inside NSGridView need a sensible width or they collapse.
    func translatesAutoresizingMenuItemIntoConstraints() {
        translatesAutoresizingMaskIntoConstraints = false
        widthAnchor.constraint(greaterThanOrEqualToConstant: 220).isActive = true
    }
}
