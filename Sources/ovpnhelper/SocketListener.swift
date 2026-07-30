import Darwin
import Foundation
import OVPNShared

/// Listens on the helper's unix socket and fans events out to every connected client.
///
/// Two layers of access control: the socket file itself is `root:admin 0660`, and each
/// accepted connection's peer uid is re-checked against the admin group. The filesystem
/// mode does the real work; the uid check catches a socket left behind with looser
/// permissions by an older build.
final class SocketListener {
    /// All request handling happens here, so the session state machine is single-threaded.
    let workQueue = DispatchQueue(label: "com.ovpnclient.helper.work")

    private var listenFD: Int32 = -1
    private let clientsLock = NSLock()
    private var clients: [LineSocket] = []
    private var acceptThread: Thread?

    var onRequest: ((HelperRequest, LineSocket) -> Void)?

    func start(atPath path: String) throws {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.createFailed(errno) }

        // A stale socket file from a previous run would make bind fail with EADDRINUSE.
        unlink(path)

        var addr = try makeUnixAddress(path: path)
        let previousMask = umask(0o177)   // socket lands as 0600 before we widen it
        let bound = withSockAddr(&addr) { sa, len in Darwin.bind(fd, sa, len) }
        umask(previousMask)
        guard bound == 0 else {
            let code = errno
            Darwin.close(fd)
            throw SocketError.bindFailed(code)
        }

        // Only root and admin users may talk to the helper.
        let adminGID = Self.adminGroupID()
        chown(path, 0, adminGID)
        chmod(path, 0o660)

        guard Darwin.listen(fd, 8) == 0 else {
            let code = errno
            Darwin.close(fd)
            unlink(path)
            throw SocketError.listenFailed(code)
        }

        listenFD = fd
        let thread = Thread { [weak self] in self?.acceptLoop() }
        thread.name = "helper.accept"
        acceptThread = thread
        thread.start()
    }

    private func acceptLoop() {
        while true {
            let clientFD = Darwin.accept(listenFD, nil, nil)
            if clientFD < 0 {
                if errno == EINTR { continue }
                break
            }

            let socket = LineSocket(fd: clientFD)
            guard Self.isAuthorized(uid: socket.peerUID) else {
                Log.warn("Rejected connection from uid \(socket.peerUID): not an admin user")
                socket.close()
                continue
            }

            clientsLock.lock()
            clients.append(socket)
            clientsLock.unlock()

            socket.startReading(
                onLine: { [weak self] data in
                    guard let self else { return }
                    self.workQueue.async {
                        do {
                            let request = try Wire.decode(HelperRequest.self, from: data)
                            self.onRequest?(request, socket)
                        } catch {
                            Log.warn("Could not decode request: \(error)")
                            try? socket.send(message: HelperResponse.failure("Malformed request"))
                        }
                    }
                },
                onClose: { [weak self] in
                    guard let self else { return }
                    self.clientsLock.lock()
                    self.clients.removeAll { $0 === socket }
                    self.clientsLock.unlock()
                }
            )
        }
    }

    func broadcast(_ event: HelperEvent) {
        guard let data = try? Wire.encode(HelperResponse.event(event)) else { return }
        clientsLock.lock()
        let snapshot = clients
        clientsLock.unlock()
        for client in snapshot {
            try? client.send(data)
        }
    }

    // MARK: - Authorization

    private static func adminGroupID() -> gid_t {
        if let group = getgrnam("admin") {
            return group.pointee.gr_gid
        }
        return 80   // the admin group's well-known gid on macOS
    }

    static func isAuthorized(uid: uid_t) -> Bool {
        if uid == 0 { return true }
        guard let pw = getpwuid(uid) else { return false }

        let name = pw.pointee.pw_name
        let baseGID = pw.pointee.pw_gid
        let adminGID = adminGroupID()
        if baseGID == adminGID { return true }

        var count: Int32 = 64
        var groups = [Int32](repeating: 0, count: Int(count))
        if getgrouplist(name, Int32(bitPattern: baseGID), &groups, &count) == 0 {
            return groups.prefix(Int(count)).contains(Int32(bitPattern: adminGID))
        }
        return false
    }
}
