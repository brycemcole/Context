import Foundation

struct SharedInboxMetadata: Codable {
    let id: UUID
    let originalName: String
    let contentTypeIdentifier: String
    let createdAt: Date
    let sourceURL: String?
    let sourceApplication: String?

    init(
        id: UUID,
        originalName: String,
        contentTypeIdentifier: String,
        createdAt: Date,
        sourceURL: String? = nil,
        sourceApplication: String? = nil
    ) {
        self.id = id
        self.originalName = originalName
        self.contentTypeIdentifier = contentTypeIdentifier
        self.createdAt = createdAt
        self.sourceURL = sourceURL
        self.sourceApplication = sourceApplication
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
        sourceApplication: String? = nil
    ) throws {
        let id = UUID()
        let directory = try inboxDirectory()
        let metadata = SharedInboxMetadata(
            id: id,
            originalName: originalName,
            contentTypeIdentifier: contentTypeIdentifier,
            createdAt: Date(),
            sourceURL: sourceURL,
            sourceApplication: sourceApplication
        )
        try data.write(
            to: directory.appendingPathComponent("\(id.uuidString).data"),
            options: [.atomic, .completeFileProtection]
        )
        try JSONEncoder().encode(metadata).write(
            to: directory.appendingPathComponent("\(id.uuidString).json"),
            options: [.atomic, .completeFileProtection]
        )
    }

    static func save(
        fileAt sourceURL: URL,
        originalName: String,
        contentTypeIdentifier: String,
        provenanceURL: String? = nil,
        sourceApplication: String? = nil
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
            sourceApplication: sourceApplication
        )
        try FileManager.default.copyItem(at: sourceURL, to: dataURL)
        try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: dataURL.path)
        do {
            try JSONEncoder().encode(metadata).write(to: metadataURL, options: [.atomic, .completeFileProtection])
        } catch {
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

    private static func inboxDirectory() throws -> URL {
        guard let container = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: appGroupIdentifier
        ) else { throw CocoaError(.fileNoSuchFile) }
        let directory = container.appendingPathComponent("ShareInbox", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory
    }
}
