import Foundation

public final class ProfileStore: @unchecked Sendable {
    public static let shared = ProfileStore()
    private let fileURL: URL
    private let lock = NSLock()

    public init(storageURL: URL? = nil) {
        if let storageURL {
            self.fileURL = storageURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            let dir = appSupport.appendingPathComponent("YuanFTP", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            self.fileURL = dir.appendingPathComponent("profiles.json")
        }
    }

    public func loadProfiles() -> [ConnectionProfile] {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ConnectionProfile].self, from: data)) ?? []
    }

    public func saveProfiles(_ profiles: [ConnectionProfile]) {
        lock.lock()
        defer { lock.unlock() }
        saveProfilesLocked(profiles)
    }

    /// Atomically loads the latest profiles from disk, mutates the matching profile by `id`,
    /// saves back to disk, and returns the updated list (preventing multi-window lost updates).
    @discardableResult
    public func updateProfile(id: UUID, _ mutate: (inout ConnectionProfile) -> Void) -> [ConnectionProfile] {
        lock.lock()
        defer { lock.unlock() }
        var profiles = loadProfilesLocked()
        if let idx = profiles.firstIndex(where: { $0.id == id }) {
            mutate(&profiles[idx])
            saveProfilesLocked(profiles)
        }
        return profiles
    }

    private func loadProfilesLocked() -> [ConnectionProfile] {
        guard let data = try? Data(contentsOf: fileURL) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return (try? decoder.decode([ConnectionProfile].self, from: data)) ?? []
    }

    private func saveProfilesLocked(_ profiles: [ConnectionProfile]) {
        let dir = fileURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? encoder.encode(profiles) {
            try? data.write(to: fileURL, options: .atomic)
        }
    }
}
