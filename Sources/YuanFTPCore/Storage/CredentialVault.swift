import Foundation
import CryptoKit
import Darwin

/// Local AES-GCM encrypted credential vault stored under `~/Library/Application Support/YuanFTP/` with `0600` permissions.
/// Avoids repeated macOS Keychain authorization popups on locally ad-hoc signed builds.
public final class CredentialVault: @unchecked Sendable {
    public static let shared = CredentialVault()
    private let keyURL: URL
    private let vaultURL: URL
    private let lock = NSLock()

    public init(directoryURL: URL? = nil) {
        let dir: URL
        if let directoryURL {
            dir = directoryURL
        } else {
            let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
            dir = appSupport.appendingPathComponent("YuanFTP", isDirectory: true)
        }
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.keyURL = dir.appendingPathComponent(".vault.key")
        self.vaultURL = dir.appendingPathComponent("credentials.enc")
    }

    public func setSecret(_ secret: String, for accountID: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var dict = loadAllLocked() else {
            // Never overwrite an existing unreadable/corrupt vault file.
            return
        }
        if secret.isEmpty {
            dict.removeValue(forKey: accountID)
        } else {
            dict[accountID] = secret
        }
        saveAllLocked(dict)
    }

    public func getSecret(for accountID: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return loadAllLocked()?[accountID]
    }

    public func removeSecret(for accountID: String) {
        lock.lock()
        defer { lock.unlock() }
        guard var dict = loadAllLocked() else {
            return
        }
        dict.removeValue(forKey: accountID)
        saveAllLocked(dict)
    }

    private func loadOrCreateKeyLocked() -> SymmetricKey? {
        let fm = FileManager.default
        if fm.fileExists(atPath: keyURL.path) {
            guard let existing = try? Data(contentsOf: keyURL), existing.count == 32 else {
                return nil
            }
            return SymmetricKey(data: existing)
        }
        // Refuse to mint a new key if credentials.enc already exists without a readable key.
        if fm.fileExists(atPath: vaultURL.path) {
            return nil
        }
        let key = SymmetricKey(size: .bits256)
        let raw = key.withUnsafeBytes { Data($0) }
        guard writeAtomic0600(raw, to: keyURL) else {
            return nil
        }
        return key
    }

    private func loadAllLocked() -> [String: String]? {
        let fm = FileManager.default
        if !fm.fileExists(atPath: vaultURL.path) {
            return [:]
        }
        guard let combined = try? Data(contentsOf: vaultURL),
              let key = loadOrCreateKeyLocked(),
              let box = try? AES.GCM.SealedBox(combined: combined),
              let plaintext = try? AES.GCM.open(box, using: key),
              let dict = try? JSONDecoder().decode([String: String].self, from: plaintext) else {
            return nil
        }
        return dict
    }

    private func saveAllLocked(_ dict: [String: String]) {
        guard let key = loadOrCreateKeyLocked(),
              let plaintext = try? JSONEncoder().encode(dict),
              let box = try? AES.GCM.seal(plaintext, using: key),
              let combined = box.combined else {
            return
        }
        _ = writeAtomic0600(combined, to: vaultURL)
    }

    /// Writes `data` atomically to a sibling temp file created with `0600` permissions (no `0644` TOCTOU window).
    private func writeAtomic0600(_ data: Data, to destination: URL) -> Bool {
        let dir = destination.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpPath = dir.appendingPathComponent(".\(destination.lastPathComponent).tmp.\(UUID().uuidString)").path
        let fd = tmpPath.withCString { Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL, 0o600) }
        guard fd >= 0 else { return false }
        var ok = true
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                if n < 0 {
                    if errno == EINTR { continue }
                    ok = false
                    break
                }
                if n == 0 {
                    ok = false
                    break
                }
                written += n
            }
        }
        if ok && Darwin.fsync(fd) != 0 { ok = false }
        if Darwin.close(fd) != 0 { ok = false }
        if ok {
            let renamed = tmpPath.withCString { src in
                destination.path.withCString { dst in
                    Darwin.rename(src, dst) == 0
                }
            }
            if !renamed { ok = false }
        }
        if !ok {
            tmpPath.withCString { _ = Darwin.unlink($0) }
        }
        return ok
    }
}
