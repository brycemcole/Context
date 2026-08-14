import CryptoKit
import Foundation

enum VaultThumbnailFormat {
    static let maxPixelSize = 320
    static let jpegQuality: CGFloat = 0.62
}

/// Stores the encrypted thumbnail bytes locally so a relaunch or iCloud
/// eviction does not require rehydrating the thumbnail blob from the vault.
/// The cache never stores decrypted image bytes persistently.
enum VaultThumbnailCache {
    private static let directoryName = "VaultEncryptedThumbnails"
    private static let cacheVersion = "v1"

    static func read(entryID: UUID, thumbnailBlobName: String) -> Data? {
        let url = cacheURL(entryID: entryID, thumbnailBlobName: thumbnailBlobName)
        return try? Data(contentsOf: url, options: [.mappedIfSafe])
    }

    static func store(_ encryptedData: Data, entryID: UUID, thumbnailBlobName: String) {
        guard !encryptedData.isEmpty else { return }
        do {
            let directory = try cacheDirectory()
            let url = directory.appendingPathComponent(cacheFileName(entryID: entryID, thumbnailBlobName: thumbnailBlobName))
            try encryptedData.write(to: url, options: [.atomic, .completeFileProtection])
        } catch {
            // A cache miss is recoverable; the encrypted vault remains the source.
        }
    }

    static func remove(entryID: UUID, thumbnailBlobName: String) {
        try? FileManager.default.removeItem(at: cacheURL(entryID: entryID, thumbnailBlobName: thumbnailBlobName))
    }

    private static func cacheDirectory() throws -> URL {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(cacheVersion, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func cacheURL(entryID: UUID, thumbnailBlobName: String) -> URL {
        let directory = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(directoryName, isDirectory: true)
            .appendingPathComponent(cacheVersion, isDirectory: true)
        return directory.appendingPathComponent(cacheFileName(entryID: entryID, thumbnailBlobName: thumbnailBlobName))
    }

    private static func cacheFileName(entryID: UUID, thumbnailBlobName: String) -> String {
        let digest = SHA256.hash(data: Data(thumbnailBlobName.utf8))
            .map { String(format: "%02x", $0) }
            .joined()
        return "\(entryID.uuidString)-\(digest).thumbcache"
    }
}
