import Foundation

/// Keeps imported profiles on disk under Application Support and in memory for the UI.
@MainActor
final class ProfileStore: ObservableObject {
    @Published private(set) var profiles: [Profile] = []

    private let rootDirectory: URL
    private let profilesDirectory: URL
    private let indexURL: URL

    init() {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        rootDirectory = support.appendingPathComponent("OVPNClient", isDirectory: true)
        profilesDirectory = rootDirectory.appendingPathComponent("profiles", isDirectory: true)
        indexURL = rootDirectory.appendingPathComponent("profiles.json")

        try? FileManager.default.createDirectory(at: profilesDirectory, withIntermediateDirectories: true)
        load()
    }

    // MARK: - Persistence

    private func load() {
        guard let data = try? Data(contentsOf: indexURL) else { return }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let decoded = try? decoder.decode([Profile].self, from: data) else { return }
        // Drop entries whose config file went missing so the menu never offers a dead profile.
        profiles = decoded.filter { FileManager.default.fileExists(atPath: configURL(for: $0).path) }
        if profiles.count != decoded.count { save() }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = .prettyPrinted
        guard let data = try? encoder.encode(profiles) else { return }
        try? data.write(to: indexURL, options: .atomic)
    }

    func configURL(for profile: Profile) -> URL {
        profilesDirectory.appendingPathComponent(profile.fileName)
    }

    func configText(for profile: Profile) throws -> String {
        try OVPNParser.readConfigText(at: configURL(for: profile))
    }

    // MARK: - Import

    enum ImportError: LocalizedError {
        case wrongType(String)

        var errorDescription: String? {
            switch self {
            case .wrongType(let name):
                return "'\(name)' is not an OpenVPN profile. Drop a file ending in .ovpn or .conf."
            }
        }
    }

    struct ImportResult {
        var profile: Profile
        var inlinedFiles: [String]
        /// True when an existing profile with the same name was replaced.
        var replacedExisting: Bool
    }

    @discardableResult
    func importProfile(from url: URL) throws -> ImportResult {
        let allowedExtensions = ["ovpn", "conf", "cfg"]
        guard allowedExtensions.contains(url.pathExtension.lowercased()) else {
            throw ImportError.wrongType(url.lastPathComponent)
        }

        let raw = try OVPNParser.readConfigText(at: url)
        guard OVPNParser.hasRemote(raw) else { throw OVPNParser.ParseError.notAConfig }

        // Pull in sibling certificate and key files so the stored profile stands alone.
        let inlined = OVPNParser.inlineExternalFiles(
            config: raw,
            baseDirectory: url.deletingLastPathComponent()
        )
        let unresolved = OVPNParser.unresolvedFileReferences(in: inlined.config)
        if !unresolved.isEmpty {
            throw OVPNParser.ParseError.missingFiles(unresolved)
        }

        let baseName = url.deletingPathExtension().lastPathComponent
        let summary = OVPNParser.summarize(inlined.config, fallbackName: baseName)

        // Re-importing the same file updates that entry instead of piling up copies. Matching
        // on the source path rather than the name matters: names are user-editable, so a
        // name match could silently overwrite the config of an unrelated profile that merely
        // happens to be called the same thing as the dropped file.
        let existing = profiles.first { $0.sourcePath == url.path }
        var profile = existing ?? Profile(
            name: uniqueName(from: baseName),
            fileName: ""
        )
        if existing == nil {
            profile.fileName = "\(profile.id).ovpn"
        }
        profile.remoteSummary = summary.remoteSummary
        profile.requiresUserPassword = summary.requiresUserPassword
        profile.sourcePath = url.path
        profile.addedAt = Date()

        try Data(inlined.config.utf8).write(to: configURL(for: profile), options: .atomic)
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: configURL(for: profile).path
        )

        if let index = profiles.firstIndex(where: { $0.id == profile.id }) {
            profiles[index] = profile
        } else {
            profiles.append(profile)
        }
        sortProfiles()
        save()

        return ImportResult(
            profile: profile,
            inlinedFiles: inlined.inlinedFiles,
            replacedExisting: existing != nil
        )
    }

    private func uniqueName(from base: String) -> String {
        let trimmed = base.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidate = trimmed.isEmpty ? "VPN" : trimmed
        guard profiles.contains(where: { $0.name.caseInsensitiveCompare(candidate) == .orderedSame })
        else { return candidate }

        var counter = 2
        while profiles.contains(where: { $0.name.caseInsensitiveCompare("\(candidate) \(counter)") == .orderedSame }) {
            counter += 1
        }
        return "\(candidate) \(counter)"
    }

    private func sortProfiles() {
        profiles.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    // MARK: - Mutation

    enum RenameError: LocalizedError {
        case empty
        case duplicate(String)

        var errorDescription: String? {
            switch self {
            case .empty:
                return "A server needs a name."
            case .duplicate(let name):
                return "Another server is already called '\(name)'."
            }
        }
    }

    /// Names have to stay unique because `importProfile` matches on them to decide whether a
    /// re-imported file updates an existing entry.
    func rename(_ profile: Profile, to newName: String) throws {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw RenameError.empty }

        // Only another profile counts as a clash, so re-casing a profile's own name is allowed.
        if let clash = profiles.first(where: {
            $0.id != profile.id && $0.name.caseInsensitiveCompare(trimmed) == .orderedSame
        }) {
            throw RenameError.duplicate(clash.name)
        }

        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        profiles[index].name = trimmed
        sortProfiles()
        save()
    }

    func setUsername(_ username: String?, for profile: Profile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        let trimmed = username?.trimmingCharacters(in: .whitespacesAndNewlines)
        profiles[index].username = (trimmed?.isEmpty ?? true) ? nil : trimmed
        save()
    }

    func setPassword(_ password: String?, for profile: Profile) {
        guard let index = profiles.firstIndex(where: { $0.id == profile.id }) else { return }
        Keychain.setPassword(password, account: profile.id)
        profiles[index].savesPassword = !(password?.isEmpty ?? true)
        save()
    }

    func password(for profile: Profile) -> String? {
        guard profile.savesPassword else { return nil }
        return Keychain.password(account: profile.id)
    }

    func delete(_ profile: Profile) {
        try? FileManager.default.removeItem(at: configURL(for: profile))
        Keychain.removePassword(account: profile.id)
        profiles.removeAll { $0.id == profile.id }
        save()
    }

    func profile(withID id: String) -> Profile? {
        profiles.first { $0.id == id }
    }
}
