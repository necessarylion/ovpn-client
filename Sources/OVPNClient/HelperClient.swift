import Foundation
import OVPNShared

/// The app's end of the connection to the privileged helper.
///
/// Keeps trying to reach the helper's socket in the background so the UI recovers on its own
/// after the daemon restarts, and reports whether the installed helper is the version this
/// build expects.
@MainActor
final class HelperClient: ObservableObject {
    enum Availability: Equatable {
        case connecting
        case notInstalled
        case needsUpdate(installed: Int)
        case ready(openvpnVersion: String)

        var isReady: Bool {
            if case .ready = self { return true }
            return false
        }
    }

    @Published private(set) var availability: Availability = .connecting

    var onStatus: ((VPNStatus) -> Void)?
    var onLog: ((LogLine) -> Void)?
    var onCredentialRequest: ((CredentialRequest) -> Void)?
    var onRecentLog: (([LogLine]) -> Void)?
    var onFailure: ((String) -> Void)?

    private var socket: LineSocket?
    private var retryTimer: Timer?
    /// Suppresses reconnect attempts while the installer is running.
    private var isPaused = false

    func start() {
        attemptConnection()
        retryTimer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.attemptConnection() }
        }
    }

    func stop() {
        retryTimer?.invalidate()
        retryTimer = nil
        socket?.close()
        socket = nil
    }

    func pauseReconnect() { isPaused = true }

    func resumeReconnect() {
        isPaused = false
        attemptConnection()
    }

    // MARK: - Connection

    private func attemptConnection() {
        guard !isPaused, socket == nil || socket?.isClosed == true else { return }

        guard FileManager.default.fileExists(atPath: HelperConstants.socketPath) else {
            socket = nil
            if availability != .notInstalled { availability = .notInstalled }
            return
        }

        guard let socket = try? LineSocket.connect(toUnixPath: HelperConstants.socketPath) else {
            // The socket file exists but nothing is listening — the daemon is mid-restart.
            self.socket = nil
            if availability != .notInstalled { availability = .notInstalled }
            return
        }

        self.socket = socket
        socket.startReading(
            onLine: { data in
                DispatchQueue.main.async { [weak self] in self?.handle(data) }
            },
            onClose: {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.socket = nil
                    self.availability = .connecting
                }
            }
        )

        send(.hello)
        send(.status)
    }

    private func handle(_ data: Data) {
        guard let response = try? Wire.decode(HelperResponse.self, from: data) else { return }
        switch response {
        case .hello(let version, let openvpnVersion):
            availability = version == HelperConstants.version
                ? .ready(openvpnVersion: openvpnVersion)
                : .needsUpdate(installed: version)

        case .status(let status):
            onStatus?(status)

        case .log(let lines):
            onRecentLog?(lines)

        case .accepted:
            break

        case .failure(let message):
            onFailure?(message)

        case .event(let event):
            switch event {
            case .status(let status): onStatus?(status)
            case .log(let line): onLog?(line)
            case .needCredentials(let request): onCredentialRequest?(request)
            }
        }
    }

    // MARK: - Sending

    func send(_ request: HelperRequest) {
        guard let socket, !socket.isClosed else { return }
        do {
            try socket.send(message: request)
        } catch {
            socket.close()
            self.socket = nil
            availability = .connecting
        }
    }
}
