import Darwin
import Foundation
import OVPNShared

/// Privileged helper for OVPN Client.
///
/// Runs as a launchd daemon under root because creating a `utun` device and editing the
/// routing table needs it. The unprotected part of the app never has to be privileged: it
/// just sends profile text over a unix socket that only admin users can open.
final class HelperDaemon {
    private let listener = SocketListener()
    private lazy var session = VPNSession(queue: listener.workQueue)

    func run() -> Never {
        guard getuid() == 0 else {
            FileHandle.standardError.write(Data("ovpnhelper must run as root.\n".utf8))
            exit(1)
        }

        prepareDirectories()
        installSignalHandlers()

        session.onStatusChange = { [weak self] status in
            self?.listener.broadcast(.status(status))
        }
        session.onLog = { [weak self] line in
            self?.listener.broadcast(.log(line))
        }
        session.onCredentialRequest = { [weak self] request in
            self?.listener.broadcast(.needCredentials(request))
        }

        listener.onRequest = { [weak self] request, client in
            self?.handle(request, from: client)
        }

        do {
            try listener.start(atPath: HelperConstants.socketPath)
        } catch {
            Log.error("Could not start listening: \(error.localizedDescription)")
            exit(1)
        }

        Log.info("ovpnhelper \(HelperConstants.version) ready on \(HelperConstants.socketPath)")
        RunLoop.current.run()
        exit(0)
    }

    // MARK: - Requests

    private func handle(_ request: HelperRequest, from client: LineSocket) {
        switch request {
        case .hello:
            reply(.hello(version: HelperConstants.version, openvpnVersion: openvpnVersion()), to: client)

        case .status:
            reply(.status(session.status), to: client)

        case .recentLog:
            reply(.log(session.recentLog), to: client)

        case .connect(let connectRequest):
            do {
                try session.connect(connectRequest)
                reply(.accepted, to: client)
            } catch {
                let message = error.localizedDescription
                Log.warn("Connect failed: \(message)")
                reply(.failure(message), to: client)
                listener.broadcast(
                    .status(
                        VPNStatus(
                            state: .failed,
                            profileID: connectRequest.profileID,
                            profileName: connectRequest.profileName,
                            detail: message
                        )
                    )
                )
            }

        case .disconnect:
            session.disconnect()
            reply(.accepted, to: client)

        case .provideCredentials(let reply):
            session.provideCredentials(reply)

        case .cancelCredentials:
            session.cancelCredentials()
        }
    }

    private func reply(_ response: HelperResponse, to client: LineSocket) {
        try? client.send(message: response)
    }

    // MARK: - Setup

    private func prepareDirectories() {
        let manager = FileManager.default
        try? manager.createDirectory(
            atPath: HelperConstants.runtimeDirectory,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }

    private func openvpnVersion() -> String {
        let output = Shell.run(HelperConstants.openvpnBinaryPath, ["--version"], timeout: 5)
        // OpenVPN exits non-zero after --version, so judge by whether we got a first line.
        guard let first = output.stdout.components(separatedBy: "\n").first, !first.isEmpty else {
            return "unknown"
        }
        return first
    }

    private func installSignalHandlers() {
        // Never leave a tunnel up or DNS pointing at a dead server if launchd stops us.
        for signalNumber in [SIGTERM, SIGINT] {
            signal(signalNumber, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: signalNumber, queue: listener.workQueue)
            source.setEventHandler { [weak self] in
                Log.info("Shutting down.")
                self?.session.shutdownImmediately()
                unlink(HelperConstants.socketPath)
                exit(0)
            }
            source.resume()
            signalSources.append(source)
        }
        // A management or client socket peer going away must not kill the daemon.
        signal(SIGPIPE, SIG_IGN)
    }

    private var signalSources: [DispatchSourceSignal] = []
}

// Held in a top-level binding so the daemon outlives this statement; `run()` never returns,
// and a temporary here would be treated as dead while its signal sources still reference it.
let daemon = HelperDaemon()
daemon.run()
