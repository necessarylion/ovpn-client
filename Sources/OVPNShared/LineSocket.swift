import Darwin
import Foundation

public enum SocketError: LocalizedError {
    case pathTooLong(String)
    case createFailed(Int32)
    case connectFailed(Int32)
    case bindFailed(Int32)
    case listenFailed(Int32)
    case writeFailed(Int32)
    case notConnected

    public var errorDescription: String? {
        switch self {
        case .pathTooLong(let path):
            return "Socket path is too long: \(path)"
        case .createFailed(let code):
            return "Could not create socket: \(String(cString: strerror(code)))"
        case .connectFailed(let code):
            return "Could not connect to the helper: \(String(cString: strerror(code)))"
        case .bindFailed(let code):
            return "Could not bind socket: \(String(cString: strerror(code)))"
        case .listenFailed(let code):
            return "Could not listen on socket: \(String(cString: strerror(code)))"
        case .writeFailed(let code):
            return "Could not write to socket: \(String(cString: strerror(code)))"
        case .notConnected:
            return "The helper connection is closed."
        }
    }
}

/// Fills in a `sockaddr_un` for a filesystem path, rejecting paths that do not fit
/// in the fixed-size `sun_path` field.
public func makeUnixAddress(path: String) throws -> sockaddr_un {
    var addr = sockaddr_un()
    addr.sun_family = sa_family_t(AF_UNIX)
    addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)

    let bytes = Array(path.utf8)
    let capacity = MemoryLayout.size(ofValue: addr.sun_path)
    guard bytes.count < capacity else { throw SocketError.pathTooLong(path) }

    withUnsafeMutableBytes(of: &addr.sun_path) { raw in
        raw.copyBytes(from: bytes)
        raw[bytes.count] = 0
    }
    return addr
}

public func withSockAddr<T>(
    _ addr: inout sockaddr_un,
    _ body: (UnsafePointer<sockaddr>, socklen_t) -> T
) -> T {
    withUnsafePointer(to: &addr) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
            body(sa, socklen_t(MemoryLayout<sockaddr_un>.size))
        }
    }
}

/// A connected unix-domain socket that speaks newline-delimited messages.
///
/// Reads happen on a dedicated thread with a blocking `read(2)`; writes are serialised
/// with a lock so either side can send from any queue.
public final class LineSocket {
    private let fd: Int32
    private let writeLock = NSLock()
    private var closed = false
    private let closedLock = NSLock()
    private var readThread: Thread?

    public private(set) var peerUID: uid_t = 0
    public private(set) var peerGID: gid_t = 0

    public init(fd: Int32) {
        self.fd = fd
        // Without this a write to a socket whose peer has gone away kills the process.
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))

        var uid: uid_t = 0
        var gid: gid_t = 0
        if getpeereid(fd, &uid, &gid) == 0 {
            peerUID = uid
            peerGID = gid
        }
    }

    public static func connect(toUnixPath path: String) throws -> LineSocket {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw SocketError.createFailed(errno) }

        var addr = try makeUnixAddress(path: path)
        let result = withSockAddr(&addr) { sa, len in Darwin.connect(fd, sa, len) }
        guard result == 0 else {
            let code = errno
            Darwin.close(fd)
            throw SocketError.connectFailed(code)
        }
        return LineSocket(fd: fd)
    }

    public var isClosed: Bool {
        closedLock.lock()
        defer { closedLock.unlock() }
        return closed
    }

    /// Spawns the read loop. `onLine` is called for each complete message, `onClose`
    /// exactly once when the peer disconnects or `close()` is called.
    public func startReading(
        onLine: @escaping (Data) -> Void,
        onClose: @escaping () -> Void
    ) {
        let thread = Thread { [weak self] in
            guard let self else { return }
            var pending = Data()
            var buffer = [UInt8](repeating: 0, count: 64 * 1024)

            readLoop: while true {
                let count = read(self.fd, &buffer, buffer.count)
                if count > 0 {
                    pending.append(contentsOf: buffer[0..<count])
                    while let newline = pending.firstIndex(of: 0x0A) {
                        let line = pending[pending.startIndex..<newline]
                        pending = pending[(newline + 1)...]
                        if !line.isEmpty { onLine(Data(line)) }
                    }
                    // Guard against a peer that never sends a newline.
                    if pending.count > 32 * 1024 * 1024 { break readLoop }
                } else if count == 0 {
                    break readLoop
                } else {
                    if errno == EINTR { continue }
                    break readLoop
                }
            }

            self.close()
            onClose()
        }
        thread.name = "LineSocket.read"
        thread.stackSize = 512 * 1024
        readThread = thread
        thread.start()
    }

    public func send(_ data: Data) throws {
        guard !isClosed else { throw SocketError.notConnected }
        writeLock.lock()
        defer { writeLock.unlock() }

        try data.withUnsafeBytes { raw in
            var offset = 0
            let base = raw.bindMemory(to: UInt8.self).baseAddress!
            while offset < raw.count {
                let written = write(fd, base + offset, raw.count - offset)
                if written > 0 {
                    offset += written
                } else {
                    if errno == EINTR { continue }
                    throw SocketError.writeFailed(errno)
                }
            }
        }
    }

    public func send<T: Encodable>(message: T) throws {
        try send(Wire.encode(message))
    }

    public func close() {
        closedLock.lock()
        let alreadyClosed = closed
        closed = true
        closedLock.unlock()
        guard !alreadyClosed else { return }
        // Unblocks a read loop parked in read(2).
        shutdown(fd, SHUT_RDWR)
        Darwin.close(fd)
    }
}
