import Foundation
import OVPNShared

/// Owns the lifetime of one OpenVPN process: config staging, launch, management wiring,
/// and teardown.
///
/// Every method must be called on `queue`, which is the listener's single work queue. That
/// keeps the state machine free of locks — management notifications, client requests and
/// process exits are all funnelled through the same serial queue.
final class VPNSession {
    private let queue: DispatchQueue

    private var process: Process?
    private var management: ManagementSession?
    private var stderrPipe: Pipe?
    private var connectTimeout: DispatchWorkItem?

    /// Credentials supplied with the connect request, used to answer the first prompt.
    private var offeredUsername: String?
    private var offeredPassword: String?
    private var offeredCredentialsUsed = false
    private var pendingPrompt: ManagementSession.PasswordPrompt?
    /// A connection waiting for the previous one to finish shutting down, i.e. a server switch.
    private var pendingConnect: ConnectRequest?

    private var logBuffer: [LogLine] = []
    private let logBufferLimit = 600

    /// Set while we are deliberately tearing the tunnel down, so the process exiting is
    /// reported as `disconnected` rather than `failed`.
    private var isStopping = false
    /// Why the tunnel is going down, when it is going down because something went wrong.
    /// Kept separate from `authFailureMessage` because OpenVPN exits 0 in response to our
    /// SIGTERM even when the reason we sent it was a failure.
    private var terminationFailure: String?
    /// The server's explanation for a rejected login, shown above the retry prompt.
    private var authFailureMessage: String?

    private(set) var status = VPNStatus.disconnected

    var onStatusChange: ((VPNStatus) -> Void)?
    var onLog: ((LogLine) -> Void)?
    var onCredentialRequest: ((CredentialRequest) -> Void)?

    init(queue: DispatchQueue) {
        self.queue = queue
    }

    var recentLog: [LogLine] { logBuffer }

    // MARK: - Connect

    /// Starts a tunnel, or switches to a different one if something is already connected.
    ///
    /// A switch has to wait for the old OpenVPN to actually exit before starting the new one.
    /// Starting both at once looks like it works, but the old process's termination handler
    /// arrives a moment later and tears down the session that just started — so the user sees
    /// the new connection fail for no visible reason.
    func connect(_ request: ConnectRequest) throws {
        // Validated up front so a profile that cannot possibly work never takes down a
        // working tunnel. startSession sanitizes again; it is only string work on a few KB.
        _ = try ConfigSanitizer.sanitize(request.config)

        guard process == nil else {
            pendingConnect = request
            updateStatus {
                $0.state = .disconnecting
                $0.detail = "Switching to \(request.profileName)…"
            }
            stop(reason: nil, graceful: true)
            return
        }

        try startSession(request)
    }

    private func startSession(_ request: ConnectRequest) throws {
        let sanitized = try ConfigSanitizer.sanitize(request.config)
        for directive in Set(sanitized.removedDirectives).sorted() {
            appendLog("Ignored '\(directive)' from the profile: running scripts is not allowed.")
        }

        let paths = try stageRuntimeFiles(config: sanitized.config)

        offeredUsername = request.username
        offeredPassword = request.password
        offeredCredentialsUsed = false
        pendingPrompt = nil
        terminationFailure = nil
        authFailureMessage = nil
        isStopping = false
        logBuffer.removeAll()

        let process = Process()
        process.executableURL = URL(fileURLWithPath: HelperConstants.openvpnBinaryPath)
        process.arguments = [
            "--config", paths.config,
            "--management", paths.managementSocket, "unix",
            "--management-hold",
            "--management-query-passwords",
            // Level 1 is the tightest setting that actually works: it permits OpenVPN's
            // built-in helpers (/sbin/ifconfig, /sbin/route — without which the utun device
            // cannot be configured at all on macOS) while still refusing user-defined
            // scripts. Level 0 blocks ifconfig too and makes every connection fail during
            // interface setup. Hard-coded here so a profile cannot raise it to 2.
            "--script-security", "1",
            // Re-prompt for credentials in place instead of exiting on a bad password.
            "--auth-retry", "interact",
            "--connect-retry-max", "3",
            "--verb", "3",
        ]
        process.currentDirectoryURL = URL(fileURLWithPath: HelperConstants.runtimeDirectory)
        process.environment = ["PATH": "/usr/sbin:/usr/bin:/sbin:/bin"]

        let errPipe = Pipe()
        process.standardError = errPipe
        process.standardOutput = errPipe
        stderrPipe = errPipe
        errPipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard !data.isEmpty, let self else { return }
            let text = String(decoding: data, as: UTF8.self)
            self.queue.async {
                for line in text.components(separatedBy: "\n") where !line.trimmingCharacters(in: .whitespaces).isEmpty {
                    self.appendLog(line)
                }
            }
        }

        process.terminationHandler = { [weak self] finished in
            guard let self else { return }
            self.queue.async {
                // Ignore an exit from a session we have already moved on from, so a late
                // notification cannot dismantle the current one.
                guard self.process === finished else { return }
                self.handleProcessExit(status: finished.terminationStatus)
            }
        }

        do {
            try process.run()
        } catch {
            cleanupRuntimeFiles()
            throw error
        }

        self.process = process
        updateStatus {
            $0 = VPNStatus(
                state: .connecting,
                profileID: request.profileID,
                profileName: request.profileName,
                detail: "Starting OpenVPN…"
            )
        }
        appendLog("Connecting to \(request.profileName)…")

        let management = ManagementSession(socketPath: paths.managementSocket, queue: queue)
        wire(management, profileName: request.profileName)
        self.management = management

        // The management socket appears a beat after launch, so connect off the work queue
        // to avoid blocking every other request while we poll for it.
        DispatchQueue.global().async { [weak self] in
            let connected = management.connect()
            guard let self else { return }
            self.queue.async {
                guard self.management === management else { return }
                if connected {
                    management.begin()
                } else {
                    self.fail(reason: "Could not talk to OpenVPN's management interface.")
                }
            }
        }

        scheduleConnectTimeout()
    }

    private func scheduleConnectTimeout() {
        connectTimeout?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, self.status.state != .connected, self.process != nil else { return }
            self.fail(reason: "Timed out while connecting.")
        }
        connectTimeout = item
        queue.asyncAfter(deadline: .now() + 75, execute: item)
    }

    private func wire(_ management: ManagementSession, profileName: String) {
        management.onState = { [weak self] name, detail, localIP, remoteIP in
            self?.handleState(name: name, detail: detail, localIP: localIP, remoteIP: remoteIP)
        }

        management.onByteCount = { [weak self] bytesIn, bytesOut in
            guard let self, self.status.state == .connected else { return }
            self.updateStatus {
                $0.bytesIn = bytesIn
                $0.bytesOut = bytesOut
            }
        }

        management.onPasswordPrompt = { [weak self] prompt in
            self?.handlePasswordPrompt(prompt, profileName: profileName)
        }

        management.onVerificationFailed = { [weak self] realm, reason in
            guard let self else { return }
            let message = reason.map { "The server rejected the credentials: \($0)" }
                ?? "The server rejected the username or password."
            self.appendLog(message)
            self.authFailureMessage = message
            // OpenVPN sends a fresh >PASSWORD prompt after this because of
            // --auth-retry interact, so just make sure we ask the user next time.
            self.offeredCredentialsUsed = true
            _ = realm
        }

        management.onFatal = { [weak self] text in
            self?.fail(reason: text)
        }
    }

    // MARK: - State handling

    private func handleState(name: String, detail: String, localIP: String?, remoteIP: String?) {
        let mapped: VPNState?
        switch name.uppercased() {
        case "CONNECTING", "RESOLVE", "TCP_CONNECT", "WAIT":
            mapped = .connecting
        case "AUTH", "AUTH_PENDING":
            mapped = .authenticating
        case "GET_CONFIG":
            mapped = .fetchingConfig
        case "ASSIGN_IP", "ADD_ROUTES":
            mapped = .assigningIP
        case "CONNECTED":
            mapped = .connected
        case "RECONNECTING":
            mapped = .reconnecting
        case "EXITING":
            mapped = nil   // the process exit handler decides success vs failure
        default:
            mapped = nil
        }

        guard let state = mapped else { return }

        updateStatus {
            $0.state = state
            $0.detail = detail.isEmpty || detail == "SUCCESS" ? nil : detail
            if let localIP { $0.localIP = localIP }
            if let remoteIP { $0.serverIP = remoteIP }
            if state == .connected {
                if $0.connectedSince == nil { $0.connectedSince = Date() }
            } else {
                $0.connectedSince = nil
            }
        }

        if state == .connected {
            connectTimeout?.cancel()
            connectTimeout = nil
            appendLog("Connected.")
        } else if state == .reconnecting {
            scheduleConnectTimeout()
        }
    }

    private func handlePasswordPrompt(_ prompt: ManagementSession.PasswordPrompt, profileName: String) {
        // OpenVPN names the realm it wants, which is more reliable than guessing from the
        // shape of the prompt: "Private Key" asks for a password only, and so do some
        // password-only auth setups.
        let kind: CredentialKind = prompt.realm.localizedCaseInsensitiveContains("private key")
            ? .privateKey
            : .userPassword

        if !offeredCredentialsUsed, prompt.challengeText == nil,
           let password = offeredPassword, !password.isEmpty {
            offeredCredentialsUsed = true
            management?.answer(
                prompt: prompt,
                username: offeredUsername,
                password: password,
                challengeResponse: nil
            )
            return
        }

        pendingPrompt = prompt
        updateStatus { $0.state = .authenticating }
        // The user may take a while over the prompt, so stop the connect deadline running
        // while we wait for them; provideCredentials starts a fresh one.
        connectTimeout?.cancel()
        connectTimeout = nil

        onCredentialRequest?(
            CredentialRequest(
                kind: kind,
                profileName: profileName,
                message: authFailureMessage,
                challengeText: prompt.challengeText,
                echoChallenge: prompt.echoChallenge
            )
        )
        authFailureMessage = nil
    }

    func provideCredentials(_ reply: CredentialReply) {
        guard let prompt = pendingPrompt else { return }
        pendingPrompt = nil
        // Remember them so an --auth-retry re-prompt for the same secret is answered
        // without bothering the user again.
        offeredUsername = reply.username ?? offeredUsername
        offeredPassword = reply.password ?? offeredPassword
        offeredCredentialsUsed = true
        management?.answer(
            prompt: prompt,
            username: reply.username ?? offeredUsername,
            password: reply.password,
            challengeResponse: reply.challengeResponse
        )
        // Cancelling and retrying should not inherit the old deadline.
        scheduleConnectTimeout()
    }

    func cancelCredentials() {
        pendingPrompt = nil
        appendLog("Cancelled at the credentials prompt.")
        stop(reason: nil, graceful: true)
    }

    // MARK: - Disconnect

    func disconnect() {
        // An explicit disconnect cancels a switch that has not started yet.
        pendingConnect = nil
        guard process != nil else {
            updateStatus { $0 = .disconnected }
            return
        }
        updateStatus { $0.state = .disconnecting }
        stop(reason: nil, graceful: true)
    }

    private func fail(reason: String) {
        appendLog(reason)
        stop(reason: reason, graceful: true)
    }

    /// Tears the tunnel down. A non-nil `reason` means we end in `.failed` rather than
    /// `.disconnected`.
    private func stop(reason: String?, graceful: Bool) {
        isStopping = true
        if let reason { terminationFailure = reason }

        connectTimeout?.cancel()
        connectTimeout = nil
        pendingPrompt = nil

        if let management, graceful {
            // SIGTERM via the management interface lets OpenVPN remove its own routes.
            management.requestShutdown()
        } else if let process, process.isRunning {
            // No management channel (it never came up, or this is a hard stop), so signal
            // the process directly instead of leaving it running.
            kill(process.processIdentifier, SIGTERM)
        }

        let process = self.process
        // Escalate if OpenVPN has not gone away on its own.
        queue.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self, let process, process.isRunning else { return }
            Log.warn("OpenVPN did not exit after SIGTERM; killing it.")
            kill(process.processIdentifier, SIGKILL)
            _ = self
        }
    }

    private func handleProcessExit(status exitStatus: Int32) {
        stderrPipe?.fileHandleForReading.readabilityHandler = nil
        stderrPipe = nil
        management?.close()
        management = nil
        process = nil
        connectTimeout?.cancel()
        connectTimeout = nil
        pendingPrompt = nil

        cleanupRuntimeFiles()

        // Either we never asked OpenVPN to stop, or we asked it to stop *because* something
        // went wrong. Note the exit status is no help here: OpenVPN exits 0 in response to
        // the SIGTERM we send even when the reason we sent it was a timeout or a fatal error.
        if !isStopping || terminationFailure != nil {
            let detail = terminationFailure
                ?? authFailureMessage
                ?? "OpenVPN stopped unexpectedly (exit status \(exitStatus)). See the connection log."
            appendLog(detail)
            updateStatus {
                $0 = VPNStatus(
                    state: .failed,
                    profileID: $0.profileID,
                    profileName: $0.profileName,
                    detail: detail
                )
            }
        } else {
            appendLog("Disconnected.")
            updateStatus { $0 = .disconnected }
        }

        isStopping = false
        terminationFailure = nil
        authFailureMessage = nil
        offeredUsername = nil
        offeredPassword = nil
        offeredCredentialsUsed = false

        // A server switch was waiting for this teardown to finish.
        if let pending = pendingConnect {
            pendingConnect = nil
            do {
                try startSession(pending)
            } catch {
                let detail = error.localizedDescription
                appendLog(detail)
                updateStatus {
                    $0 = VPNStatus(
                        state: .failed,
                        profileID: pending.profileID,
                        profileName: pending.profileName,
                        detail: detail
                    )
                }
            }
        }
    }

    /// Called when the daemon is shutting down; makes sure we never leave a tunnel behind.
    func shutdownImmediately() {
        if let process, process.isRunning {
            kill(process.processIdentifier, SIGTERM)
            let deadline = Date().addingTimeInterval(3)
            while process.isRunning && Date() < deadline { usleep(50_000) }
            if process.isRunning { kill(process.processIdentifier, SIGKILL) }
        }
        cleanupRuntimeFiles()
    }

    // MARK: - Runtime files

    private struct RuntimePaths {
        var config: String
        var managementSocket: String
    }

    private func stageRuntimeFiles(config: String) throws -> RuntimePaths {
        let directory = HelperConstants.runtimeDirectory
        let manager = FileManager.default
        try? manager.removeItem(atPath: directory)
        try manager.createDirectory(
            atPath: directory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        let configPath = directory + "/session.ovpn"
        try Data(config.utf8).write(to: URL(fileURLWithPath: configPath), options: .atomic)
        try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: configPath)

        return RuntimePaths(config: configPath, managementSocket: directory + "/management.sock")
    }

    private func cleanupRuntimeFiles() {
        try? FileManager.default.removeItem(atPath: HelperConstants.runtimeDirectory)
    }

    // MARK: - Plumbing

    private func updateStatus(_ mutate: (inout VPNStatus) -> Void) {
        var copy = status
        mutate(&copy)
        guard copy != status else { return }
        status = copy
        onStatusChange?(copy)
    }

    private func appendLog(_ text: String) {
        let line = LogLine(text: text)
        logBuffer.append(line)
        if logBuffer.count > logBufferLimit {
            logBuffer.removeFirst(logBuffer.count - logBufferLimit)
        }
        onLog?(line)
    }
}
