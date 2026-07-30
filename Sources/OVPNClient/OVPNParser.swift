import Foundation

/// Reads a `.ovpn` file well enough to summarise it and to make it self-contained.
///
/// Configs handed out by VPN providers come in two shapes: one file with `<ca>…</ca>`
/// blocks inlined, or a folder of `client.ovpn` plus `ca.crt`, `client.key` and friends.
/// The second shape cannot be sent to the helper as-is — the helper deliberately refuses
/// to read files off disk on the user's behalf — so at import time we pull the referenced
/// files into inline blocks and store a single self-contained profile.
enum OVPNParser {

    /// Directives whose argument names a file, mapped to the inline tag OpenVPN accepts.
    /// `dh` and `pkcs12` are included because OpenVPN reads them inline too.
    private static let inlinableDirectives = [
        "ca", "cert", "key", "dh", "tls-auth", "tls-crypt", "tls-crypt-v2",
        "secret", "crl-verify", "extra-certs", "pkcs12",
    ]

    /// Files OpenVPN expects as raw bytes rather than PEM text.
    private static let binaryDirectives: Set<String> = ["pkcs12"]

    struct Summary {
        var remoteSummary: String?
        var requiresUserPassword: Bool
        var suggestedName: String
    }

    struct InlineResult {
        var config: String
        /// Files the config referenced that we could not find next to it.
        var missingFiles: [String] = []
        /// Inline blocks we created, for the import confirmation message.
        var inlinedFiles: [String] = []
    }

    enum ParseError: LocalizedError {
        case unreadable(String)
        case notAConfig
        case missingFiles([String])

        var errorDescription: String? {
            switch self {
            case .unreadable(let reason):
                return "Could not read the file: \(reason)"
            case .notAConfig:
                return "That does not look like an OpenVPN profile — no 'remote' server line was found."
            case .missingFiles(let files):
                let list = files.map { "• \($0)" }.joined(separator: "\n")
                return """
                This profile refers to files that are not in the same folder:

                \(list)

                Drag in the .ovpn together with those files, or ask for a version that has \
                the certificates inlined.
                """
            }
        }
    }

    // MARK: - Reading

    /// Reads a config file as text, tolerating the Latin-1 files some providers still ship.
    static func readConfigText(at url: URL) throws -> String {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch {
            throw ParseError.unreadable(error.localizedDescription)
        }
        if let text = String(data: data, encoding: .utf8) { return text }
        if let text = String(data: data, encoding: .isoLatin1) { return text }
        throw ParseError.unreadable("unsupported text encoding")
    }

    // MARK: - Summary

    static func summarize(_ config: String, fallbackName: String) -> Summary {
        var remote: String?
        var proto: String?
        var requiresUserPassword = false

        forEachDirective(in: config) { directive, arguments, _ in
            switch directive {
            case "remote" where remote == nil:
                guard let host = arguments.first else { return }
                let port = arguments.count > 1 ? arguments[1] : nil
                remote = port.map { "\(host):\($0)" } ?? host
                if arguments.count > 2 { proto = arguments[2].lowercased() }
            case "proto" where proto == nil:
                proto = arguments.first?.lowercased()
            case "auth-user-pass":
                requiresUserPassword = true
            default:
                break
            }
        }

        var summary = remote
        if let remote, let proto {
            let normalized = proto.hasPrefix("tcp") ? "tcp" : proto
            summary = "\(remote) · \(normalized.uppercased())"
        }

        return Summary(
            remoteSummary: summary,
            requiresUserPassword: requiresUserPassword,
            suggestedName: fallbackName
        )
    }

    static func hasRemote(_ config: String) -> Bool {
        var found = false
        forEachDirective(in: config) { directive, _, _ in
            if directive == "remote" || directive == "remote-random-hostname" { found = true }
        }
        return found
    }

    // MARK: - Making a config self-contained

    static func inlineExternalFiles(config: String, baseDirectory: URL) -> InlineResult {
        var result = InlineResult(config: config)
        var output: [String] = []
        var appended: [String] = []
        var inlineTag: String?
        var keyDirection: String?
        let existingTags = inlineTags(in: config)

        for rawLine in normalizeNewlines(config).components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if let tag = inlineTag {
                output.append(rawLine)
                if trimmed.lowercased() == "</\(tag)>" { inlineTag = nil }
                continue
            }
            if isInlineOpenTag(trimmed) {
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

            guard inlinableDirectives.contains(directive),
                  tokens.count > 1,
                  !existingTags.contains(directive)
            else {
                output.append(rawLine)
                continue
            }

            let reference = tokens[1]
            // `tls-auth ta.key 1` also carries the key direction, which has to survive as
            // a separate `key-direction` line once the key itself becomes inline.
            if (directive == "tls-auth" || directive == "secret"), tokens.count > 2 {
                keyDirection = tokens[2]
            }

            let fileURL = resolve(reference: reference, relativeTo: baseDirectory)
            guard let fileURL, let block = makeInlineBlock(directive: directive, fileURL: fileURL) else {
                result.missingFiles.append(reference)
                output.append(rawLine)
                continue
            }

            output.append("# inlined by OVPN Client: \(trimmed)")
            appended.append(block)
            result.inlinedFiles.append(fileURL.lastPathComponent)
        }

        if let keyDirection, !hasDirective("key-direction", in: config) {
            output.append("key-direction \(keyDirection)")
        }

        var combined = output.joined(separator: "\n")
        if !appended.isEmpty {
            combined += "\n\n" + appended.joined(separator: "\n\n")
        }
        if !combined.hasSuffix("\n") { combined += "\n" }
        result.config = combined
        return result
    }

    private static func resolve(reference: String, relativeTo base: URL) -> URL? {
        let candidates: [URL] = reference.hasPrefix("/")
            ? [URL(fileURLWithPath: reference)]
            : [
                base.appendingPathComponent(reference),
                // Some bundles reference files with a stale folder prefix.
                base.appendingPathComponent(URL(fileURLWithPath: reference).lastPathComponent),
            ]
        return candidates.first { FileManager.default.fileExists(atPath: $0.path) }
    }

    private static func makeInlineBlock(directive: String, fileURL: URL) -> String? {
        guard let data = try? Data(contentsOf: fileURL) else { return nil }
        let body: String
        if binaryDirectives.contains(directive) {
            body = data.base64EncodedString(options: [.lineLength64Characters])
        } else {
            guard let text = String(data: data, encoding: .utf8) ?? String(data: data, encoding: .isoLatin1)
            else { return nil }
            body = text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        guard !body.isEmpty else { return nil }
        return "<\(directive)>\n\(body)\n</\(directive)>"
    }

    /// File directives still pointing at a relative path after inlining. The helper rejects
    /// these, so we catch them at import time with a message the user can act on.
    static func unresolvedFileReferences(in config: String) -> [String] {
        var missing: [String] = []
        let existingTags = inlineTags(in: config)
        forEachDirective(in: config) { directive, arguments, _ in
            guard inlinableDirectives.contains(directive),
                  let reference = arguments.first,
                  !existingTags.contains(directive),
                  !reference.hasPrefix("/")
            else { return }
            missing.append(reference)
        }
        return missing
    }

    // MARK: - Small helpers

    static func normalizeNewlines(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
    }

    private static func isInlineOpenTag(_ trimmed: String) -> Bool {
        trimmed.hasPrefix("<") && !trimmed.hasPrefix("</") && trimmed.hasSuffix(">")
    }

    static func inlineTags(in config: String) -> Set<String> {
        var tags: Set<String> = []
        for line in normalizeNewlines(config).components(separatedBy: "\n") {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if isInlineOpenTag(trimmed) {
                tags.insert(String(trimmed.dropFirst().dropLast()).lowercased())
            }
        }
        return tags
    }

    private static func hasDirective(_ name: String, in config: String) -> Bool {
        var found = false
        forEachDirective(in: config) { directive, _, _ in
            if directive == name { found = true }
        }
        return found
    }

    /// Walks non-comment directives outside inline blocks.
    static func forEachDirective(
        in config: String,
        _ body: (_ directive: String, _ arguments: [String], _ rawLine: String) -> Void
    ) {
        var inlineTag: String?
        for rawLine in normalizeNewlines(config).components(separatedBy: "\n") {
            let trimmed = rawLine.trimmingCharacters(in: .whitespaces)

            if let tag = inlineTag {
                if trimmed.lowercased() == "</\(tag)>" { inlineTag = nil }
                continue
            }
            if isInlineOpenTag(trimmed) {
                inlineTag = String(trimmed.dropFirst().dropLast()).lowercased()
                continue
            }
            if trimmed.isEmpty || trimmed.hasPrefix("#") || trimmed.hasPrefix(";") { continue }

            let tokens = tokenize(trimmed)
            guard let directive = tokens.first?.lowercased() else { continue }
            body(directive, Array(tokens.dropFirst()), rawLine)
        }
    }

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
