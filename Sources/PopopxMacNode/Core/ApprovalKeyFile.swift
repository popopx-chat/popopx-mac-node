import Foundation

/// Shared loader for the three HMAC approval keys (privacy proposals, one-shot
/// approvals, assistant gates). Two failure modes used to be swallowed:
///
/// * an unreadable key file was treated as an absent one, so the next write
///   replaced this install's key and voided every pending receipt;
/// * a failed `chmod 0600` left a world-readable key behind.
///
/// Both now fail closed: the caller keeps a memory-only signer, an unreadable
/// file is never overwritten, and a file whose permissions could not be
/// tightened is removed rather than kept.
enum ApprovalKeyFile {
    enum Loaded {
        case loaded(Data)
        case created(Data, persisted: Bool)
    }

    static func loadOrCreate(at url: URL, generate: () -> Data) -> Loaded {
        var existing: Data?
        do {
            existing = try Data(contentsOf: url)
        } catch {
            // An unreadable key is not an absent key.
            if FileManager.default.fileExists(atPath: url.path) {
                return .created(generate(), persisted: false)
            }
        }
        if let existing, existing.count >= 16 {
            return .loaded(existing)
        }
        let fresh = generate()
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try fresh.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        } catch {
            try? FileManager.default.removeItem(at: url)
            return .created(fresh, persisted: false)
        }
        return .created(fresh, persisted: true)
    }
}
