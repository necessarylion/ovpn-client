import Foundation

struct Profile: Codable, Identifiable, Equatable, Hashable {
    var id: String
    var name: String
    /// File name inside the store's `profiles` directory.
    var fileName: String
    var addedAt: Date
    /// Remembered so the credentials prompt can be pre-filled.
    var username: String?
    /// Whether a password for this profile is stored in the Keychain.
    var savesPassword: Bool
    /// e.g. "vpn.example.com:1194 udp" — shown under the profile name.
    var remoteSummary: String?
    var requiresUserPassword: Bool
    /// Where this profile was imported from, so re-importing the same file updates this entry
    /// instead of adding a duplicate. Nil for profiles saved before this was recorded.
    var sourcePath: String?

    init(
        id: String = UUID().uuidString,
        name: String,
        fileName: String,
        addedAt: Date = Date(),
        username: String? = nil,
        savesPassword: Bool = false,
        remoteSummary: String? = nil,
        requiresUserPassword: Bool = false,
        sourcePath: String? = nil
    ) {
        self.id = id
        self.name = name
        self.fileName = fileName
        self.addedAt = addedAt
        self.username = username
        self.savesPassword = savesPassword
        self.remoteSummary = remoteSummary
        self.requiresUserPassword = requiresUserPassword
        self.sourcePath = sourcePath
    }
}
