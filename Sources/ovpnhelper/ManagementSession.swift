import Foundation
import OVPNShared

/// Talks to a running OpenVPN process over its management interface.
///
/// OpenVPN is started with `--management <socket> unix --management-hold
/// --management-query-passwords`, so it waits for us before touching the network. That
/// gives us a window to subscribe to state, log and byte-count notifications, and it means
/// credentials are answered over this socket instead of being written to disk.
final class ManagementSession {
    /// Which secret OpenVPN is asking for; the string is OpenVPN's own name for it and has
    /// to be echoed back verbatim in the reply.
    struct PasswordPrompt {
        var realm: String            // "Auth", "Private Key", …
        var needsUsername: Bool
        var challengeText: String?
        var echoChallenge: Bool
    }

    private let socketPath: String
    private var socket: LineSocket?
    private let queue: DispatchQueue

    var onReady: (() -> Void)?
    var onState: ((_ name: String, _ detail: String, _ localIP: String?, _ remoteIP: String?) -> Void)?
    var onByteCount: ((_ bytesIn: UInt64, _ bytesOut: UInt64) -> Void)?
    var onPasswordPrompt: ((PasswordPrompt) -> Void)?
    var onVerificationFailed: ((_ realm: String, _ reason: String?) -> Void)?
    var onFatal: ((String) -> Void)?
    var onClose: (() -> Void)?

    init(socketPath: String, queue: DispatchQueue) {
        self.socketPath = socketPath
        self.queue = queue
    }

    /// OpenVPN creates the management socket a moment after launch, so poll briefly.
    func connect(timeout: TimeInterval = 10) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let socket = try? LineSocket.connect(toUnixPath: socketPath) {
                self.socket = socket
                socket.startReading(
                    onLine: { [weak self] data in
                        guard let self else { return }
                        let line = String(decoding: data, as: UTF8.self)
                            .trimmingCharacters(in: CharacterSet(charactersIn: "\r\n"))
                        self.queue.async { self.handle(line: line) }
                    },
                    onClose: { [weak self] in
                        guard let self else { return }
                        self.queue.async { self.onClose?() }
                    }
                )
                return true
            }
            usleep(100_000)
        }
        return false
    }

    func close() {
        socket?.close()
        socket = nil
    }

    // MARK: - Commands

    func send(_ command: String) {
        guard let socket else { return }
        try? socket.send(Data((command + "\n").utf8))
    }

    /// Subscribe to notifications and let OpenVPN out of its startup hold.
    ///
    /// Deliberately no `log on`: OpenVPN already writes every one of those lines to stderr,
    /// which the session captures from the moment the process starts, so subscribing here as
    /// well would put each line in the log twice.
    func begin() {
        send("state on")
        send("bytecount 2")
        send("hold release")
    }

    func answer(prompt: PasswordPrompt, username: String?, password: String?, challengeResponse: String?) {
        if prompt.needsUsername, let username {
            send("username \(quote(prompt.realm)) \(quote(username))")
        }
        var secret = password ?? ""
        // A static challenge is answered inside the password field, not as its own reply.
        if prompt.challengeText != nil, let challengeResponse, !challengeResponse.isEmpty {
            secret = "SCRV1:\(base64(secret)):\(base64(challengeResponse))"
        }
        send("password \(quote(prompt.realm)) \(quote(secret))")
    }

    /// Ask OpenVPN to shut down cleanly so it can tear down routes it installed.
    func requestShutdown() {
        send("signal SIGTERM")
    }

    private func quote(_ value: String) -> String {
        let escaped = value
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    private func base64(_ value: String) -> String {
        Data(value.utf8).base64EncodedString()
    }

    // MARK: - Parsing

    private func handle(line: String) {
        guard !line.isEmpty else { return }

        guard line.hasPrefix(">") else {
            // Replies to our own commands. Only failures are interesting.
            if line.hasPrefix("ERROR:") { Log.warn("management: \(line)") }
            return
        }

        guard let colon = line.firstIndex(of: ":") else { return }
        let kind = String(line[line.index(after: line.startIndex)..<colon]).uppercased()
        let payload = String(line[line.index(after: colon)...])

        switch kind {
        case "INFO":
            onReady?()
        case "STATE":
            handleState(payload)
        case "BYTECOUNT":
            let parts = payload.split(separator: ",")
            if parts.count >= 2 {
                onByteCount?(UInt64(parts[0]) ?? 0, UInt64(parts[1]) ?? 0)
            }
        case "PASSWORD":
            handlePassword(payload)
        case "FATAL":
            onFatal?(payload)
        case "HOLD":
            // Belt and braces: if we somehow missed the >INFO greeting, still release.
            send("hold release")
        default:
            break
        }
    }

    private func handleState(_ payload: String) {
        // time,state,description,local_ip,remote_ip,remote_port,local_port,…
        let fields = payload.components(separatedBy: ",")
        guard fields.count >= 2 else { return }
        let name = fields[1]
        let detail = fields.count > 2 ? fields[2] : ""
        let localIP = fields.count > 3 && !fields[3].isEmpty ? fields[3] : nil
        let remoteIP = fields.count > 4 && !fields[4].isEmpty ? fields[4] : nil
        onState?(name, detail, localIP, remoteIP)
    }

    private func handlePassword(_ payload: String) {
        if payload.hasPrefix("Verification Failed:") {
            let rest = payload.dropFirst("Verification Failed:".count).trimmingCharacters(in: .whitespaces)
            let realm = firstQuoted(in: rest) ?? "Auth"
            var reason: String?
            if let open = rest.range(of: "['"), let close = rest.range(of: "']", options: .backwards),
               open.upperBound < close.lowerBound {
                reason = String(rest[open.upperBound..<close.lowerBound])
            }
            onVerificationFailed?(realm, reason)
            return
        }

        guard payload.hasPrefix("Need"), let realm = firstQuoted(in: payload) else { return }
        let needsUsername = payload.contains("username/password")

        // Static challenge form: … SC:<echo>,<challenge text>
        var challengeText: String?
        var echoChallenge = false
        if let marker = payload.range(of: "SC:") {
            let tail = payload[marker.upperBound...]
            let parts = tail.split(separator: ",", maxSplits: 1)
            if parts.count == 2 {
                echoChallenge = parts[0].trimmingCharacters(in: .whitespaces) == "1"
                challengeText = String(parts[1])
            }
        }

        onPasswordPrompt?(
            PasswordPrompt(
                realm: realm,
                needsUsername: needsUsername,
                challengeText: challengeText,
                echoChallenge: echoChallenge
            )
        )
    }

    private func firstQuoted(in text: String) -> String? {
        guard let start = text.firstIndex(of: "'") else { return nil }
        let afterStart = text.index(after: start)
        guard let end = text[afterStart...].firstIndex(of: "'") else { return nil }
        return String(text[afterStart..<end])
    }
}
