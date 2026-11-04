import Foundation

struct SharedInboxMetadata: Codable {
    let id: UUID
    let originalName: String
    let contentTypeIdentifier: String
    let createdAt: Date
    let sourceURL: String?
    let sourceApplication: String?
    let destinationFolderID: UUID?

    init(
        id: UUID,
        originalName: String,
        contentTypeIdentifier: String,
        createdAt: Date,
        sourceURL: String? = nil,
        sourceApplication: String? = nil,
        destinationFolderID: UUID? = nil
    ) {
        self.id = id
        self.originalName = originalName
        self.contentTypeIdentifier = contentTypeIdentifier
        self.createdAt = createdAt
        self.sourceURL = sourceURL
        self.sourceApplication = sourceApplication
        self.destinationFolderID = destinationFolderID
    }
}

struct SharedInboxItem {
    let metadata: SharedInboxMetadata
    let dataURL: URL
    let metadataURL: URL
}

enum VaultShareInbox {
    static let appGroupIdentifier = "group.com.bryce.vault"

    static func save(
        data: Data,
        originalName: String,
        contentTypeIdentifier: String,
        sourceURL: String? = nil,
        sourceApplication: String? = nil,
        destinationFolderID: UUID? = nil
    ) throws {
        let id = UUID()
        let directory = try inboxDirectory()
        let metadata = SharedInboxMetadata(
            id: id,
            originalName: originalName,
            contentTypeIdentifier: contentTypeIdentifier,
            createdAt: Date(),
            sourceURL: sourceURL,
            sourceApplication: sourceApplication,
            destinationFolderID: destinationFolderID
        )
        try data.write(
            to: directory.appendingPathComponent("\(id.uuidString).data"),
            options: [.atomic, .completeFileProtectionUnlessOpen]
        )
        try JSONEncoder().encode(metadata).write(
            to: directory.appendingPathComponent("\(id.uuidString).json"),
            options: [.atomic, .completeFileProtectionUnlessOpen]
        )
    }

    static func save(
        fileAt sourceURL: URL,
        originalName: String,
        contentTypeIdentifier: String,
        provenanceURL: String? = nil,
        sourceApplication: String? = nil,
        destinationFolderID: UUID? = nil
    ) throws {
        let id = UUID()
        let directory = try inboxDirectory()
        let dataURL = directory.appendingPathComponent("\(id.uuidString).data")
        let metadataURL = directory.appendingPathComponent("\(id.uuidString).json")
        let metadata = SharedInboxMetadata(
            id: id,
            originalName: originalName,
            contentTypeIdentifier: contentTypeIdentifier,
            createdAt: Date(),
            sourceURL: provenanceURL,
            sourceApplication: sourceApplication,
            destinationFolderID: destinationFolderID
        )
        try copyFileContents(at: sourceURL, to: dataURL)
        do {
            try JSONEncoder().encode(metadata).write(
                to: metadataURL,
                options: [.atomic, .completeFileProtectionUnlessOpen]
            )
        } catch {
            VaultPrivacyLog.failure("share inbox metadata write failed", error: error, category: "share-inbox")
            try? FileManager.default.removeItem(at: dataURL)
            throw error
        }
    }

    static func pendingItems() throws -> [SharedInboxItem] {
        let directory = try inboxDirectory()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        return files.filter { $0.pathExtension == "json" }.compactMap { metadataURL in
            guard let data = try? Data(contentsOf: metadataURL),
                  let metadata = try? JSONDecoder().decode(SharedInboxMetadata.self, from: data) else { return nil }
            let dataURL = directory.appendingPathComponent("\(metadata.id.uuidString).data")
            guard FileManager.default.fileExists(atPath: dataURL.path) else { return nil }
            return SharedInboxItem(metadata: metadata, dataURL: dataURL, metadataURL: metadataURL)
        }.sorted { $0.metadata.createdAt < $1.metadata.createdAt }
    }

    static func remove(_ item: SharedInboxItem) {
        try? FileManager.default.removeItem(at: item.dataURL)
        try? FileManager.default.removeItem(at: item.metadataURL)
    }

    @discardableResult
    static func discardPendingItems() throws -> Int {
        try discardPendingItems(in: inboxDirectory())
    }

    @discardableResult
    static func discardPendingItems(in directory: URL) throws -> Int {
        let fileManager = FileManager.default
        let files = try fileManager.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        guard !files.isEmpty else { return 0 }
        let itemCount = Set(files.map { $0.deletingPathExtension().lastPathComponent }).count
        let discardedDirectory = directory
            .deletingLastPathComponent()
            .appendingPathComponent("ShareInbox-Discarded-\(UUID().uuidString)", isDirectory: true)
        try fileManager.moveItem(at: directory, to: discardedDirectory)
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            try? fileManager.moveItem(at: discardedDirectory, to: directory)
            throw error
        }
        try? fileManager.removeItem(at: discardedDirectory)
        return itemCount
    }

    private static func inboxDirectory() throws -> URL {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) else { throw CocoaError(.fileNoSuchFile) }
        let directory = container.appendingPathComponent("ShareInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }

    private static func copyFileContents(at sourceURL: URL, to destinationURL: URL) throws {
        let temporaryURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).partial-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: temporaryURL.path, contents: nil)
        let input = try FileHandle(forReadingFrom: sourceURL)
        let output = try FileHandle(forWritingTo: temporaryURL)
        do {
            // Pool drain per chunk: FileHandle.read returns autoreleased
            // Data, so a bare loop pins the entire shared file (a 2 GB video
            // share would be killed by iOS before it ever reached the inbox).
            while true {
                let chunk: Data? = try autoreleasepool {
                    try input.read(upToCount: 4 * 1024 * 1024)
                }
                guard let chunk, !chunk.isEmpty else { break }
                try output.write(contentsOf: chunk)
            }
            try input.close()
            try output.synchronize()
            try output.close()
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.completeUnlessOpen],
                ofItemAtPath: temporaryURL.path
            )
            try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
        } catch {
            try? input.close()
            try? output.close()
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }
}
