import AppKit
import Combine
import Foundation
import OVPNShared

/// The single source of truth the menu bar, the servers window and the log window all read.
@MainActor
final class AppState: ObservableObject {
    let store = ProfileStore()
    let helper = HelperClient()

    @Published private(set) var status: VPNStatus = .disconnected
    @Published private(set) var logLines: [LogLine] = []
    @Published private(set) var availability: HelperClient.Availability = .connecting
    @Published private(set) var isInstallingHelper = false

    /// Set when the user asks to connect before the helper is installed, so we can carry on
    /// with the connection once installation finishes.
    private var pendingConnectProfileID: String?
    private var isShowingCredentialsPrompt = false
    private var cancellables: Set<AnyCancellable> = []

    var activeProfile: Profile? {
        guard let id = status.profileID else { return nil }
        return store.profile(withID: id)
    }

    var isConnected: Bool { status.state == .connected }

    func start() {
        helper.onStatus = { [weak self] status in self?.apply(status: status) }
        helper.onLog = { [weak self] line in self?.append(logLines: [line]) }
        helper.onRecentLog = { [weak self] lines in self?.append(logLines: lines) }
        helper.onCredentialRequest = { [weak self] request in self?.handle(credentialRequest: request) }
        helper.onFailure = { [weak self] message in self?.presentError(message) }

        helper.$availability
            .receive(on: RunLoop.main)
            .sink { [weak self] availability in
                self?.handle(availability: availability)
            }
            .store(in: &cancellables)

        helper.start()
    }

    // MARK: - Helper lifecycle

    private func handle(availability: HelperClient.Availability) {
        self.availability = availability
        guard availability.isReady, let profileID = pendingConnectProfileID else { return }
        pendingConnectProfileID = nil
        if let profile = store.profile(withID: profileID) {
            connect(to: profile)
        }
    }

    /// Returns true when the helper is ready to take commands. Otherwise it starts the
    /// install flow and returns false.
    private func ensureHelperReady(thenConnectTo profile: Profile? = nil) -> Bool {
        switch availability {
        case .ready:
            return true

        case .connecting:
            presentError("Still connecting to the background helper. Try again in a moment.")
            return false

        case .notInstalled, .needsUpdate:
            pendingConnectProfileID = profile?.id
            promptToInstallHelper(isUpdate: {
                if case .needsUpdate = availability { return true }
                return false
            }())
            return false
        }
    }

    private func promptToInstallHelper(isUpdate: Bool) {
        guard !isInstallingHelper else { return }

        guard HelperInstaller.payloadIsPresent() else {
            presentError(
                """
                This copy of the app is missing its bundled OpenVPN components, so it cannot \
                set up the background helper. Build the app with Scripts/build-app.sh and run \
                the .app it produces.
                """
            )
            return
        }

        let alert = NSAlert()
        alert.messageText = isUpdate ? "Update the background helper" : "Set up OVPN Client"
        alert.informativeText = isUpdate
            ? """
            The installed background helper is from an older version of this app. Updating it \
            needs your administrator password once.
            """
            : """
            OpenVPN needs administrator rights to create a network interface and change \
            routes, so OVPN Client installs a small background helper.

            You will be asked for your password once now. After that, connecting and \
            disconnecting never asks again.
            """
        alert.addButton(withTitle: isUpdate ? "Update" : "Install Helper")
        alert.addButton(withTitle: "Not Now")
        NSApp.activate(ignoringOtherApps: true)

        guard alert.runModal() == .alertFirstButtonReturn else {
            pendingConnectProfileID = nil
            return
        }

        installHelper()
    }

    func installHelper() {
        guard !isInstallingHelper else { return }
        isInstallingHelper = true
        helper.pauseReconnect()

        // The authorisation dialog blocks, so keep it off the main thread.
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: Error?
            do {
                try HelperInstaller.install()
            } catch {
                failure = error
            }

            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.isInstallingHelper = false
                self.helper.resumeReconnect()

                if let failure {
                    self.pendingConnectProfileID = nil
                    if case HelperInstaller.InstallError.cancelled = failure { return }
                    self.presentError(failure.localizedDescription)
                }
            }
        }
    }

    func uninstallHelper() {
        let alert = NSAlert()
        alert.messageText = "Remove the background helper?"
        alert.informativeText = """
        This disconnects any active VPN and removes the helper from your system. Your saved \
        servers are kept. You will need your administrator password.
        """
        alert.addButton(withTitle: "Remove")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate(ignoringOtherApps: true)
        guard alert.runModal() == .alertFirstButtonReturn else { return }

        helper.pauseReconnect()
        DispatchQueue.global(qos: .userInitiated).async {
            var failure: Error?
            do {
                try HelperInstaller.uninstall()
            } catch {
                failure = error
            }
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                self.helper.resumeReconnect()
                if let failure, !(failure is HelperInstaller.InstallError) {
                    self.presentError(failure.localizedDescription)
                } else if let error = failure as? HelperInstaller.InstallError,
                          case .cancelled = error {
                    return
                } else if let failure {
                    self.presentError(failure.localizedDescription)
                }
            }
        }
    }

    // MARK: - Connecting

    func connect(to profile: Profile) {
        guard ensureHelperReady(thenConnectTo: profile) else { return }

        let config: String
        do {
            config = try store.configText(for: profile)
        } catch {
            presentError("Could not read '\(profile.name)': \(error.localizedDescription)")
            return
        }

        logLines.removeAll()
        // Optimistic state so the menu reacts instantly rather than after the round trip.
        status = VPNStatus(
            state: .connecting,
            profileID: profile.id,
            profileName: profile.name,
            detail: "Starting…"
        )

        helper.send(
            .connect(
                ConnectRequest(
                    profileID: profile.id,
                    profileName: profile.name,
                    config: config,
                    username: profile.username,
                    password: store.password(for: profile)
                )
            )
        )
    }

    func disconnect() {
        guard case .ready = availability else { return }
        helper.send(.disconnect)
    }

    func toggleConnection() {
        if status.state == .connected || status.state.isBusy {
            disconnect()
        } else if let profile = activeProfile ?? store.profiles.first {
            connect(to: profile)
        }
    }

    // MARK: - Credentials

    private func handle(credentialRequest request: CredentialRequest) {
        guard !isShowingCredentialsPrompt else { return }
        isShowingCredentialsPrompt = true
        defer { isShowingCredentialsPrompt = false }

        let profile = activeProfile
        let answer = CredentialsPrompt.run(
            request: request,
            suggestedUsername: profile?.username,
            canSavePassword: profile != nil
        )

        guard let answer else {
            helper.send(.cancelCredentials)
            return
        }

        if let profile {
            if request.kind == .userPassword, let username = answer.username {
                store.setUsername(username, for: profile)
            }
            // A one-time code is only valid once, so a password paired with one is not saved.
            let isReusable = answer.challengeResponse?.isEmpty ?? true
            if answer.savePassword && isReusable {
                store.setPassword(answer.password, for: profile)
            }
        }

        helper.send(
            .provideCredentials(
                CredentialReply(
                    kind: request.kind,
                    username: answer.username,
                    password: answer.password,
                    challengeResponse: answer.challengeResponse
                )
            )
        )
    }

    // MARK: - Importing

    /// Imports one or more dropped files and reports the outcome in a single alert.
    func importProfiles(from urls: [URL]) {
        var imported: [String] = []
        var failures: [String] = []

        for url in urls {
            do {
                let result = try store.importProfile(from: url)
                let suffix = result.replacedExisting ? " (updated)" : ""
                imported.append(result.profile.name + suffix)
            } catch {
                failures.append("\(url.lastPathComponent): \(error.localizedDescription)")
            }
        }

        if !failures.isEmpty {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = imported.isEmpty
                ? "Could not add that profile"
                : "Some profiles could not be added"
            alert.informativeText = failures.joined(separator: "\n\n")
            alert.addButton(withTitle: "OK")
            NSApp.activate(ignoringOtherApps: true)
            alert.runModal()
        }
    }

    func delete(_ profile: Profile) {
        if status.profileID == profile.id, status.state != .disconnected {
            disconnect()
        }
        store.delete(profile)
    }

    // MARK: - Plumbing

    private func apply(status newStatus: VPNStatus) {
        status = newStatus
        if newStatus.state == .failed, let detail = newStatus.detail {
            Notifier.show(title: "VPN connection failed", body: detail)
        }
    }

    private func append(logLines newLines: [LogLine]) {
        logLines.append(contentsOf: newLines)
        if logLines.count > 800 {
            logLines.removeFirst(logLines.count - 800)
        }
    }

    func requestRecentLog() {
        helper.send(.recentLog)
    }

    private func presentError(_ message: String) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "OVPN Client"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
