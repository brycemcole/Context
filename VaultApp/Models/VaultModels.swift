import Foundation
import UniformTypeIdentifiers

struct VaultConfig: Codable, Equatable, Sendable {
    static let fileName = "vault.config.json"

    var version: Int
    var vaultId: UUID
    var createdAt: Date
    var kdf: KDFConfig
    /// A random data-encryption key, authenticated and wrapped by the PIN key.
    /// Older version-1 vaults omit this and continue to use their derived key.
    var wrappedMasterKeyBase64: String? = nil
    var recoveryKDF: KDFConfig? = nil
    var recoveryWrappedMasterKeyBase64: String? = nil
    /// Records the strongest key-wrapping format successfully written. Older
    /// configurations omit this and continue through the legacy readers.
    var keyWrappingVersion: Int? = nil
}

struct KDFConfig: Codable, Equatable, Sendable {
    var algorithm: String
    var iterations: Int
    var saltBase64: String
    var keyByteCount: Int
}

struct VaultHealthReport: Equatable, Sendable {
    var checkedAt: Date
    var entryCount: Int
    var folderCount: Int
    var encryptedFileCount: Int
    var encryptedByteCount: Int64
    var missingFileNames: [String]
    var orphanedFileNames: [String]

    var isHealthy: Bool { missingFileNames.isEmpty }
}

/// Result of actually decrypting stored blobs and authenticating their
/// AES-GCM tags. The reference-level `VaultHealthReport` can only prove a file
/// exists; this proves it can still be read.
struct VaultIntegrityReport: Equatable, Sendable {
    var checkedAt: Date
    var verifiedCount: Int
    var failedEntryIDs: [UUID]
    var failedNames: [String]
    var checkedByteCount: Int64
    var wasSampled: Bool
    var wasCancelled: Bool

    var isHealthy: Bool { failedEntryIDs.isEmpty }
}

/// Where stored bytes are actually going, so "Storage Health" can answer the
/// question people really ask: what is using space, and what can I reclaim?
struct VaultStorageBreakdown: Equatable, Sendable {
    var activeByteCount: Int64
    var trashedByteCount: Int64
    var duplicateByteCount: Int64
    var thumbnailByteCount: Int64
    var orphanedByteCount: Int64
    var byKind: [VaultItemKind: Int64]

    /// Bytes that can be recovered without losing anything the user still has.
    var reclaimableByteCount: Int64 { trashedByteCount + duplicateByteCount + orphanedByteCount }
}

struct VaultManifest: Codable, Equatable, Sendable {
    static let fileName = "manifest.vault"

    var version: Int
    var updatedAt: Date
    var entries: [VaultEntry]
    var folders: [VaultFolder]?
    var purgedEntryIDs: [UUID]? = nil
    var deletedFolderIDs: [UUID]? = nil

    static var empty: VaultManifest {
        VaultManifest(version: 4, updatedAt: Date(), entries: [], folders: [])
    }
}

struct VaultFolder: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: UUID
    var name: String
    var createdAt: Date
    var iconName: String?
    var isPrivate: Bool? = nil
    var pinHash: String? = nil
    var isHidden: Bool? = nil
    var parentID: UUID? = nil
    var coverEntryID: UUID? = nil
    var automaticNamingEnabled: Bool? = nil
    var isFavorite: Bool? = nil
    /// User-defined pill ordering. Optional so historical encrypted manifests
    /// keep decoding without a destructive migration; `nil` sorts last and
    /// falls back to the previous name/creation ordering.
    var sortIndex: Int? = nil

    var displayIconName: String { iconName ?? "folder.fill" }
    var privateFolder: Bool { isPrivate == true }
    var hiddenFolder: Bool { isHidden == true }
    var requiresPIN: Bool { pinHash != nil }
    var usesAutomaticNaming: Bool { automaticNamingEnabled == true }
    var favorite: Bool { isFavorite == true }

    static let iconChoices = [
        "folder.fill", "photo.fill", "video.fill", "doc.fill", "person.fill",
        "heart.fill", "star.fill", "briefcase.fill", "house.fill", "cloud.fill",
        "airplane", "gamecontroller.fill", "music.note", "paintpalette.fill", "archivebox.fill"
    ]
}

struct VaultEntry: Codable, Identifiable, Equatable, Hashable, Sendable {
    var id: UUID
    var originalName: String
    var contentTypeIdentifier: String
    var importedAt: Date
    var plainByteCount: Int64
    var encryptedByteCount: Int64
    var blobName: String
    var kind: VaultItemKind
    var folderID: UUID?
    var deletedAt: Date?
    var lastPageIndex: Int? = nil
    var lastChapterIndex: Int? = nil
    var readerHighlights: [ReaderHighlight]? = nil
    var bookSeries: String? = nil
    var bookTitle: String? = nil
    var bookAuthor: String? = nil
    var bookSummary: String? = nil
    var bookVolume: Double? = nil
    var bookChapter: Double? = nil
    var pageCount: Int? = nil
    var contentHash: String? = nil
    var thumbnailBlobName: String? = nil
    var isFavorite: Bool? = nil
    var bookmarkedPages: [Int]? = nil
    var reportedPages: [Int]? = nil
    var lastReadAt: Date? = nil
    var completedAt: Date? = nil
    var readingSeconds: Double? = nil
    var linkTitle: String? = nil
    var linkSubtitle: String? = nil
    var linkMetadataFetchedAt: Date? = nil
    var linkMetadataVersion: Int? = nil
    var linkResolvedVideoURL: String? = nil
    var isEphemeralDuplicate: Bool? = nil
    var imageFingerprint: VaultImageFingerprint? = nil
    var duplicateOfEntryID: UUID? = nil
    var duplicateSimilarity: Double? = nil
    /// Additive capture metadata. These remain optional so historical
    /// manifests decode without a destructive migration.
    var capturedAt: Date? = nil
    var sourceURL: String? = nil
    var sourceApplication: String? = nil
    /// Original location used by the reversible Hide context-menu action.
    /// Optional so every historical encrypted manifest remains decodable.
    var hiddenFromFolderID: UUID? = nil
    var tags: [String]? = nil
    var userNotes: String? = nil
    /// Produced exclusively by Apple's on-device Vision/PDF frameworks and
    /// stored inside the encrypted manifest.
    var ocrText: String? = nil
    var ocrIndexedAt: Date? = nil
    var ocrVersion: Int? = nil
    /// On-device speech transcription for audio and video, stored inside the
    /// encrypted manifest exactly like `ocrText`.
    var transcriptText: String? = nil
    var transcriptIndexedAt: Date? = nil
    var transcriptVersion: Int? = nil
    /// Reachability bookkeeping for saved links, so a library does not quietly
    /// fill with dead references.
    var linkLastCheckedAt: Date? = nil
    var linkLastStatusCode: Int? = nil
    var linkIsUnreachable: Bool? = nil

    var favorite: Bool { isFavorite == true }
    var ephemeralDuplicate: Bool { isEphemeralDuplicate == true }
    var unreachableLink: Bool { linkIsUnreachable == true }

    var contentType: UTType {
        UTType(contentTypeIdentifier) ?? .data
    }

    var displaySize: String {
        ByteCountFormatter.string(fromByteCount: plainByteCount, countStyle: .file)
    }

    var isSocialPostArchive: Bool {
        contentTypeIdentifier == UTType.contextSocialPost.identifier
            || URL(fileURLWithPath: originalName).pathExtension.caseInsensitiveCompare(
                SocialPostArchiveService.fileExtension
            ) == .orderedSame
    }

    var displaySystemImage: String {
        isSocialPostArchive ? "text.below.photo.fill" : kind.systemImage
    }
}

struct ReaderHighlight: Codable, Equatable, Hashable, Identifiable, Sendable {
    var id: UUID = UUID()
    var chapterIndex: Int
    var text: String
    var createdAt: Date = Date()
}

enum VaultVisibilityPolicy {
    static func isInHiddenHierarchy(folderID: UUID?, folders: [VaultFolder]) -> Bool {
        var currentID = folderID
        var visited = Set<UUID>()
        while let id = currentID, visited.insert(id).inserted,
              let folder = folders.first(where: { $0.id == id }) {
            if folder.hiddenFolder { return true }
            currentID = folder.parentID
        }
        return false
    }

    static func entryCanAppearInAggregate(
        _ entry: VaultEntry,
        folders: [VaultFolder],
        unlockedFolderIDs: Set<UUID>
    ) -> Bool {
        var currentID = entry.folderID
        var visited = Set<UUID>()
        while let id = currentID, visited.insert(id).inserted,
              let folder = folders.first(where: { $0.id == id }) {
            // Unlocking permits direct navigation. It must never republish a
            // hidden folder's descendants into All, Favorites, or Recents.
            if folder.hiddenFolder { return false }
            if folder.privateFolder, !unlockedFolderIDs.contains(folder.id) { return false }
            currentID = folder.parentID
        }
        return true
    }

    static func folderCanAppearInAggregate(
        _ folder: VaultFolder,
        folders: [VaultFolder],
        unlockedFolderIDs: Set<UUID>
    ) -> Bool {
        var current: VaultFolder? = folder
        var visited = Set<UUID>()
        while let value = current, visited.insert(value.id).inserted {
            if value.hiddenFolder { return false }
            if value.privateFolder, !unlockedFolderIDs.contains(value.id) { return false }
            current = value.parentID.flatMap { id in folders.first { $0.id == id } }
        }
        return true
    }
}

enum VaultItemKind: String, Codable, CaseIterable, Sendable {
    case photo
    case video
    case link
    case comic
    case ebook
    case document
    /// Voice memos and music. Older manifests never wrote this value, so
    /// existing audio files remain `.other` until they are re-imported or
    /// reclassified; decoding stays backward compatible either way.
    case audio
    case other

    var systemImage: String {
        switch self {
        case .photo:
            "photo"
        case .video:
            "play.rectangle"
        case .link:
            "link"
        case .comic:
            "books.vertical.fill"
        case .ebook:
            "book.closed.fill"
        case .document:
            "doc.text"
        case .audio:
            "waveform"
        case .other:
            "doc"
        }
    }
}

struct ImportPayload: @unchecked Sendable {
    var data: Data
    var originalName: String
    var contentType: UTType
    var kind: VaultItemKind
    var capturedAt: Date? = nil
    var sourceURL: String? = nil
    var sourceApplication: String? = nil
    var displayTitle: String? = nil
    var displaySubtitle: String? = nil
    var thumbnailData: Data? = nil
    /// Optional metadata carried by an encrypted Context backup. Normal file
    /// imports leave this nil. The store copies only user-owned/read-state
    /// fields from it and always creates fresh IDs, blob names, and duplicate
    /// bookkeeping for an additive restore.
    var restorationMetadata: VaultEntry? = nil
}

struct BookImportMetadata: Sendable {
    var series: String?
    var title: String? = nil
    var author: String? = nil
    var summary: String? = nil
    var volume: Double?
    var chapter: Double?
    var pageCount: Int?
}

enum VaultStorageKind: String, Sendable {
    case appContainer
    case iCloudContainer
    case externalFolder
}

enum VaultError: LocalizedError, Sendable {
    case missingFolder
    case missingVault
    case missingKey
    case invalidPassphrase
    case passphrasesDoNotMatch
    case weakPassphrase
    case invalidVaultConfig
    case unreadableFile(URL)
    case securityScopeLost
    case iCloudUnavailable
    case invalidPIN
    case biometricUnlockFailed
    case cryptoFailed

    var errorDescription: String? {
        switch self {
        case .missingFolder:
            "Choose a storage folder first."
        case .missingVault:
            "No encrypted storage exists in this folder yet."
        case .missingKey:
            "Unlock storage first."
        case .invalidPassphrase:
            "The PIN could not unlock this storage."
        case .passphrasesDoNotMatch:
            "The passphrases do not match."
        case .weakPassphrase:
            "Use at least 10 characters for the passphrase."
        case .invalidVaultConfig:
            "The storage configuration is missing or invalid."
        case .unreadableFile(let url):
            "Could not read \(url.lastPathComponent)."
        case .securityScopeLost:
            "Folder access expired. Choose the folder again."
        case .iCloudUnavailable:
            "iCloud Drive is unavailable. Confirm iCloud Drive is enabled for this Apple ID and try again."
        case .invalidPIN:
            "Enter a six-digit PIN."
        case .biometricUnlockFailed:
            "Face ID could not unlock storage. Enter your PIN instead."
        case .cryptoFailed:
            "Encryption or decryption failed."
        }
    }
}
