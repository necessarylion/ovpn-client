import Foundation

/// Minimal stderr logger. launchd redirects the helper's stderr to
/// /var/log/ovpnclient-helper.log, so this is where to look when debugging.
enum Log {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return formatter
    }()

    private static let lock = NSLock()

    private static func emit(_ level: String, _ message: String) {
        lock.lock()
        defer { lock.unlock() }
        FileHandle.standardError.write(
            Data("\(formatter.string(from: Date())) [\(level)] \(message)\n".utf8)
        )
    }

    static func info(_ message: String) { emit("info", message) }
    static func warn(_ message: String) { emit("warn", message) }
    static func error(_ message: String) { emit("error", message) }
}
