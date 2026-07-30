import Foundation

/// Paths and identifiers shared by the app and the privileged helper.
///
/// The helper is a plain launchd daemon rather than an `SMAppService` daemon so that
/// the app works without a Developer ID certificate. Everything it needs at runtime
/// lives under `installRoot`, which is root-owned, so a non-admin user cannot swap the
/// binaries out from under it.
public enum HelperConstants {
    /// Bumped whenever the wire protocol or the helper payload changes. The app compares
    /// this against the running helper's reply to `hello` and reinstalls on a mismatch.
    public static let version = 3

    public static let label = "com.ovpnclient.helper"
    public static let appBundleID = "com.ovpnclient.app"

    public static let installRoot = "/Library/Application Support/OVPNClient"
    public static let socketPath = "/var/run/ovpnclient.sock"
    public static let launchDaemonPlist = "/Library/LaunchDaemons/com.ovpnclient.helper.plist"

    public static var helperBinaryPath: String { installRoot + "/ovpnhelper" }
    public static var openvpnBinaryPath: String { installRoot + "/openvpn" }
    public static var libraryDirectory: String { installRoot + "/lib" }
    public static var versionFilePath: String { installRoot + "/VERSION" }
    /// Root-only scratch space for generated configs and the management socket.
    public static var runtimeDirectory: String { installRoot + "/run" }
}

// MARK: - Connection state

public enum VPNState: String, Codable, Sendable {
    case disconnected
    case connecting
    case authenticating
    case fetchingConfig
    case assigningIP
    case connected
    case reconnecting
    case disconnecting
    case failed

    public var isBusy: Bool {
        switch self {
        case .connecting, .authenticating, .fetchingConfig, .assigningIP, .reconnecting, .disconnecting:
            return true
        case .disconnected, .connected, .failed:
            return false
        }
    }

    public var displayName: String {
        switch self {
        case .disconnected: return "Not connected"
        case .connecting: return "Connecting…"
        case .authenticating: return "Authenticating…"
        case .fetchingConfig: return "Getting configuration…"
        case .assigningIP: return "Assigning IP…"
        case .connected: return "Connected"
        case .reconnecting: return "Reconnecting…"
        case .disconnecting: return "Disconnecting…"
        case .failed: return "Failed"
        }
    }
}

/// Why the helper is asking for credentials, so the app can label the prompt.
public enum CredentialKind: String, Codable, Sendable {
    case userPassword       // auth-user-pass
    case privateKey         // encrypted client key
}

/// Sent to the app when OpenVPN's management interface asks for credentials we do not
/// already have, or when a previous attempt was rejected.
public struct CredentialRequest: Codable, Sendable {
    public var kind: CredentialKind
    public var profileName: String
    /// Explanation to show above the fields, e.g. why the last attempt failed.
    public var message: String?
    /// Static challenge text from the server (typically an OTP prompt), if any.
    public var challengeText: String?
    /// Whether the challenge answer may be shown on screen rather than masked.
    public var echoChallenge: Bool

    public init(
        kind: CredentialKind,
        profileName: String,
        message: String? = nil,
        challengeText: String? = nil,
        echoChallenge: Bool = false
    ) {
        self.kind = kind
        self.profileName = profileName
        self.message = message
        self.challengeText = challengeText
        self.echoChallenge = echoChallenge
    }
}

public struct CredentialReply: Codable, Sendable {
    public var kind: CredentialKind
    public var username: String?
    public var password: String?
    public var challengeResponse: String?

    public init(
        kind: CredentialKind,
        username: String? = nil,
        password: String? = nil,
        challengeResponse: String? = nil
    ) {
        self.kind = kind
        self.username = username
        self.password = password
        self.challengeResponse = challengeResponse
    }
}

public struct VPNStatus: Codable, Sendable, Equatable {
    public var state: VPNState
    public var profileID: String?
    public var profileName: String?
    public var detail: String?
    public var localIP: String?
    public var serverIP: String?
    public var connectedSince: Date?
    public var bytesIn: UInt64
    public var bytesOut: UInt64

    public init(
        state: VPNState = .disconnected,
        profileID: String? = nil,
        profileName: String? = nil,
        detail: String? = nil,
        localIP: String? = nil,
        serverIP: String? = nil,
        connectedSince: Date? = nil,
        bytesIn: UInt64 = 0,
        bytesOut: UInt64 = 0
    ) {
        self.state = state
        self.profileID = profileID
        self.profileName = profileName
        self.detail = detail
        self.localIP = localIP
        self.serverIP = serverIP
        self.connectedSince = connectedSince
        self.bytesIn = bytesIn
        self.bytesOut = bytesOut
    }

    public static let disconnected = VPNStatus()
}

// MARK: - Requests

public struct ConnectRequest: Codable, Sendable {
    public var profileID: String
    public var profileName: String
    /// Full `.ovpn` text. The config content is sent over the socket rather than as a
    /// path so the helper never reads a file a non-root user could have tampered with
    /// or symlinked somewhere unexpected.
    public var config: String
    public var username: String?
    public var password: String?

    public init(
        profileID: String,
        profileName: String,
        config: String,
        username: String? = nil,
        password: String? = nil
    ) {
        self.profileID = profileID
        self.profileName = profileName
        self.config = config
        self.username = username
        self.password = password
    }
}

public enum HelperRequest: Codable, Sendable {
    case hello
    case connect(ConnectRequest)
    case disconnect
    case status
    /// Answer to a `needCredentials` event during an in-flight connection.
    case provideCredentials(CredentialReply)
    /// Answer to a `needCredentials` event when the user cancels the prompt.
    case cancelCredentials
    case recentLog
}

// MARK: - Responses

public enum HelperResponse: Codable, Sendable {
    case hello(version: Int, openvpnVersion: String)
    case status(VPNStatus)
    case log([LogLine])
    case accepted
    case failure(String)
    case event(HelperEvent)
}

public enum HelperEvent: Codable, Sendable {
    case status(VPNStatus)
    case log(LogLine)
    case needCredentials(CredentialRequest)
}

public struct LogLine: Codable, Sendable, Equatable {
    public var timestamp: Date
    public var text: String

    public init(timestamp: Date = Date(), text: String) {
        self.timestamp = timestamp
        self.text = text
    }
}

// MARK: - Wire format

/// Newline-delimited JSON. `JSONEncoder` escapes newlines inside strings, so a raw
/// `\n` byte always means "end of message" and framing stays trivial in both directions.
public enum Wire {
    public static func makeEncoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .secondsSince1970
        return encoder
    }

    public static func makeDecoder() -> JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return decoder
    }

    public static func encode<T: Encodable>(_ value: T) throws -> Data {
        var data = try makeEncoder().encode(value)
        data.append(0x0A)
        return data
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        try makeDecoder().decode(type, from: data)
    }
}
