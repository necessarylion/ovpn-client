import Foundation

/// Rewrites an incoming `.ovpn` into something safe to hand to a root OpenVPN process.
///
/// This is the helper's main security boundary. An OpenVPN config can name scripts to run
/// on connect (`up`, `down`, `plugin`, …), and the helper runs OpenVPN as root — so an
/// unsanitised config is a straight path from "can drop a file in the app" to "can run
/// code as root". Every directive that names something to execute is removed, and
/// `--script-security 1` is passed on the command line where the config cannot override it —
/// level 1 lets OpenVPN run its own `ifconfig`/`route` helpers but refuses user-defined
/// scripts, which is the boundary we want.
enum ConfigSanitizer {

    /// Directives that cause OpenVPN to execute an external program.
    private static let executionDirectives: Set<String> = [
        "up", "down", "route-up", "route-pre-down", "ipchange", "client-connect",
        "client-disconnect", "learn-address", "auth-user-pass-verify", "tls-verify",
        "tls-export-cert", "plugin", "script-security", "up-restart", "up-delay",
        "auth-pam", "iproute", "askpass", "cd", "chroot", "user", "group",
    ]

    /// Directives the helper owns; a config must not be able to change them.
    private static let reservedDirectives: Set<String> = [
        "management", "management-client", "management-client-auth", "management-client-pf",
        "management-client-group", "management-client-user", "management-external-cert",
        "management-external-key", "management-forget-disconnect", "management-hold",
        "management-log-cache", "management-query-passwords", "management-query-proxy",
        "management-query-remote", "management-signal", "management-up-down",
        "daemon", "syslog", "log", "log-append", "writepid", "config", "setenv-safe",
    ]

    /// Directives whose argument is a path to a certificate or key. These must be inline
    /// by the time the config reaches the helper (the app inlines them at import), because
    /// a relative path means nothing inside the helper's own working directory.
    static let fileDirectives: Set<String> = [
        "ca", "cert", "key", "dh", "tls-auth", "tls-crypt", "tls-crypt-v2",
        "secret", "crl-verify", "extra-certs", "pkcs12", "http-proxy-user-pass",
    ]

    struct Result {
        var config: String
        /// Directives dropped for safety, reported back to the user as warnings.
        var removedDirectives: [String] = []
        /// True when the config asks for a username and password.
        var needsUserPassword = false
    }

    enum SanitizeError: LocalizedError {
        case externalFileReference(directive: String, path: String)
        case empty

        var errorDescription: String? {
            switch self {
            case .externalFileReference(let directive, let path):
                return """
                This profile points at a separate file that is not bundled with it: \
                '\(directive) \(path)'. Re-add the profile with that file next to it, or use \
                an .ovpn that has its certificates inlined.
                """
            case .empty:
                return "The profile is empty."
            }
        }
    }

    static func sanitize(_ raw: String) throws -> Result {
        var result = Result(config: "")
        var output: [String] = []
        var inlineTag: String?

        for rawLine in raw.replacingOccurrences(of: "\r\n", with: "\n").components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            // Inline blocks (<ca>…</ca>) are copied through byte for byte.
            if let tag = inlineTag {
                output.append(rawLine)
                if trimmed.lowercased() == "</\(tag)>" { inlineTag = nil }
                continue
            }
            if trimmed.hasPrefix("<") && !trimmed.hasPrefix("</") && trimmed.hasSuffix(">") {
                inlineTag = String(trimmed.dropFirst().dropLast()).lowercased()
                output.append(rawLine)
                continue
            }

            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") {
                output.append(rawLine)
                continue
            }

            let tokens = tokenize(trimmed)
            guard let directive = tokens.first?.lowercased() else {
                output.append(rawLine)
                continue
            }
            let arguments = Array(tokens.dropFirst())

            if executionDirectives.contains(directive) || reservedDirectives.contains(directive) {
                result.removedDirectives.append(directive)
                output.append("# removed by OVPN Client: \(trimmed)")
                continue
            }

            // `auth-user-pass somefile` becomes a bare `auth-user-pass` so OpenVPN asks us
            // over the management interface instead of reading a file we did not send.
            if directive == "auth-user-pass" {
                result.needsUserPassword = true
                output.append("auth-user-pass")
                continue
            }

            if fileDirectives.contains(directive), let path = arguments.first {
                // An inline block elsewhere in the file satisfies the directive, in which
                // case OpenVPN ignores the argument form entirely.
                let hasInline = raw.range(of: "<\(directive)>", options: .caseInsensitive) != nil
                if hasInline {
                    output.append("# removed by OVPN Client (inline block present): \(trimmed)")
                    continue
                }
                guard path.hasPrefix("/") else {
                    throw SanitizeError.externalFileReference(directive: directive, path: path)
                }
            }

            output.append(rawLine)
        }

        var config = output.joined(separator: "\n")
        if !config.hasSuffix("\n") { config += "\n" }
        guard config.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false else {
            throw SanitizeError.empty
        }
        result.config = config
        return result
    }

    /// Splits an OpenVPN config line, honouring double quotes around arguments with spaces.
    static func tokenize(_ line: String) -> [String] {
        var tokens: [String] = []
        var current = ""
        var inQuotes = false

        for character in line {
            if character == "\"" {
                inQuotes.toggle()
            } else if character.isWhitespace && !inQuotes {
                if !current.isEmpty {
                    tokens.append(current)
                    current = ""
                }
            } else {
                current.append(character)
            }
        }
        if !current.isEmpty { tokens.append(current) }
        return tokens
    }
}
