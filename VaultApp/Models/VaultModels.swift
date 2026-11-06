import Foundation
import UniformTypeIdentifiers

struct VaultConfig: Codable, Equatable, Sendable {
    static let fileName = "vault.config.json"

    var version: Int
    var vaultId: UUID
    var createdAt: Date
    var kdf: KDFConfig
    /// The master key wrapped by a PIN-derived key. Only vaults created before
    /// Face ID unlock carry it, and it is deleted once the recovery code is
    /// confirmed. Version-1 vaults never had one and derive the key directly.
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
    /// Entries whose body lives only in the cloud mirror. Missing by design,
    /// not an error, and never counted as unreferenced.
    var cloudOnlyFileCount: Int = 0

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
    /// Entries whose body lives only in the cloud mirror. They cannot be
    /// decrypted locally without downloading the whole library back, so a
    /// check reports them as skipped rather than verified or failed.
    var skippedCloudOnlyCount: Int = 0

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
    /// Encrypted bodies that were removed locally after a verified copy
    /// reached the cloud mirror. Already reclaimed, so it is reported
    /// separately and never counted as reclaimable.
    var cloudOnlyByteCount: Int64 = 0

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
    var deletedAt: Date? = nil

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
    var pendingCompressionChoice: MediaCompressionChoice? = nil
    /// Number of consecutive failed deferred-compression attempts. Bounded so
    /// work that cannot finish (an iCloud source blob that never materializes)
    /// stops being re-tried on every app launch rather than looping forever.
    var compressionRetryCount: Int? = nil
    /// Last time the user actually looked at or opened this item. Distinct
    /// from `lastReadAt`, which only advances while paged reading is open.
    /// Optional so historical encrypted manifests keep decoding.
    var lastAccessedAt: Date? = nil
    /// When the local encrypted body was removed because a byte-verified copy
    /// already sat in the cloud mirror. `nil` means the body is on device or
    /// was never tracked; the file system remains the authority for whether a
    /// body is actually present.
    var offloadedAt: Date? = nil
    /// Set when the user asked for this body to stay on this iPhone via the
    /// long-press Download action. Optional so historical manifests decode.
    var pinnedLocally: Bool? = nil
    /// Set once storage optimization has processed this body, so the library
    /// pass never re-encodes it again. Optional so historical manifests decode.
    var storageOptimizationVersion: Int? = nil

    var favorite: Bool { isFavorite == true }
    var ephemeralDuplicate: Bool { isEphemeralDuplicate == true }
    var unreachableLink: Bool { linkIsUnreachable == true }
    var offloadedToCloud: Bool { offloadedAt != nil }

    /// Fallback ordering for storage decisions: a body that has never been
    /// explicitly accessed is dated from when it arrived.
    var lastAccessDate: Date { lastAccessedAt ?? lastReadAt ?? importedAt }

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

    var isArchivableSocialPost: Bool {
        if isSocialPostArchive { return true }
        if let sourceURL, let url = URL(string: sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return ShareAttachmentPolicy.isArchivablePostURL(url)
        }
        if let url = URL(string: originalName.trimmingCharacters(in: .whitespacesAndNewlines)) {
            return ShareAttachmentPolicy.isArchivablePostURL(url)
        }
        let lower = originalName.lowercased()
        if lower.contains("instagram.com") || lower.contains("x.com") || lower.contains("twitter.com") || lower.contains("reddit.com") || lower.contains("threads.net") || lower.contains("tiktok.com") {
            return true
        }
        return false
    }

    /// A shopping listing archived from a saved store link.
    var isStoreLinkArchive: Bool {
        contentTypeIdentifier == UTType.contextStore.identifier
            || URL(fileURLWithPath: originalName).pathExtension.caseInsensitiveCompare(
                StoreLinkArchiveService.fileExtension
            ) == .orderedSame
    }

    /// A whole-page web archive captured from a saved link.
    var isWebPageArchive: Bool {
        contentTypeIdentifier == UTType.contextPage.identifier
            || URL(fileURLWithPath: originalName).pathExtension.caseInsensitiveCompare(
                WebPageArchiveService.fileExtension
            ) == .orderedSame
    }

    var isBitcoinWallet: Bool {
        kind == .wallet
            || contentTypeIdentifier == UTType.contextBitcoinWallet.identifier
            || URL(fileURLWithPath: originalName).pathExtension.caseInsensitiveCompare(
                BitcoinWalletService.fileExtension
            ) == .orderedSame
    }

    /// Notes written in-app. Matched like `isBitcoinWallet` so notes imported
    /// by older builds (or written before the dedicated kind existed) still
    /// open in the note editor.
    var isMarkdownFile: Bool {
        ["md", "markdown", "mdown", "mkd"].contains(URL(fileURLWithPath: originalName).pathExtension.lowercased())
            || contentTypeIdentifier == "net.daringfireball.markdown"
    }

    var isSecureNote: Bool {
        !isMarkdownFile && (kind == .note
            || contentTypeIdentifier == UTType.contextNote.identifier
            || URL(fileURLWithPath: originalName).pathExtension.caseInsensitiveCompare(
                VaultNoteService.fileExtension
            ) == .orderedSame)
    }

    var displaySystemImage: String {
        if isBitcoinWallet {
            if let subtitle = linkSubtitle {
                if subtitle.localizedCaseInsensitiveContains("Ethereum") { return "diamond.fill" }
                if subtitle.localizedCaseInsensitiveContains("XRP") { return "xmark.circle.fill" }
                if subtitle.localizedCaseInsensitiveContains("Litecoin") { return "l.circle.fill" }
                if subtitle.localizedCaseInsensitiveContains("Uniswap") { return "sparkles" }
            }
            if let title = linkTitle {
                if title.localizedCaseInsensitiveContains("Ethereum") || title.localizedCaseInsensitiveContains("ETH") { return "diamond.fill" }
                if title.localizedCaseInsensitiveContains("XRP") { return "xmark.circle.fill" }
                if title.localizedCaseInsensitiveContains("Litecoin") || title.localizedCaseInsensitiveContains("LTC") { return "l.circle.fill" }
                if title.localizedCaseInsensitiveContains("Uniswap") || title.localizedCaseInsensitiveContains("UNI") { return "sparkles" }
            }
            return "bitcoinsign.circle.fill"
        }
        if isSocialPostArchive { return "text.below.photo.fill" }
        if isStoreLinkArchive { return "bag.fill" }
        if isWebPageArchive { return "doc.richtext.fill" }
        return kind.systemImage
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
    /// BIP39 seed stored as an encrypted Context wallet document. Older
    /// manifests never wrote this value, so decoding stays backward compatible.
    case wallet
    /// Text written inside the app and stored as an encrypted Context note
    /// document. Older manifests never wrote this value, so decoding stays
    /// backward compatible either way.
    case note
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
        case .wallet:
            "bitcoinsign.circle.fill"
        case .note:
            "note.text"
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
    case pinRetired
    case recoveryCodeMismatch

    var errorDescription: String? {
        switch self {
        case .missingFolder:
            "Choose a storage folder first."
        case .missingVault:
            "No encrypted storage exists in this folder yet."
        case .missingKey:
            "Unlock storage first."
        case .invalidPassphrase:
            "That code could not unlock this storage."
        case .passphrasesDoNotMatch:
            "The passphrases do not match."
        case .weakPassphrase:
            "Use at least 12 characters for the passphrase."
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
            "Face ID could not unlock storage. Use your recovery code instead."
        case .cryptoFailed:
            "Encryption or decryption failed."
        case .pinRetired:
            "This storage no longer uses a PIN. Unlock with Face ID or your recovery code."
        case .recoveryCodeMismatch:
            "That recovery code does not match this storage."
        }
    }
}

/// Human-readable failures for background operations shown in the Activity
/// log. Raw `URLError` codes surface as "NSURLErrorDomain error -2000",
/// which tells the user nothing about what actually went wrong.
enum VaultOperationError: LocalizedError, Sendable {
    case linkUnreachable(String)
    case linkWithheld(provider: String, reason: String)
    case mediaUnavailable(String)
    case importFailed(count: Int)
    case downloadFailed(String)

    var errorDescription: String? {
        switch self {
        case .linkUnreachable(let provider):
            "\(provider) didn’t return the post. It may be private, deleted, or rate limiting Context."
        case .linkWithheld(let provider, let reason):
            "\(provider) \(reason)"
        case .mediaUnavailable(let provider):
            "No downloadable media was found in this \(provider) post."
        case .importFailed(let count):
            count == 1
                ? "The item couldn’t be saved to your vault."
                : "\(count) items couldn’t be saved to your vault."
        case .downloadFailed(let name):
            "The download for \(name) didn’t complete."
        }
    }
}

struct VaultImportFailure: LocalizedError, Sendable {
    let message: String

    var errorDescription: String? { message }
}
