import AVFoundation
import Foundation
import ImageIO
import UIKit
import UniformTypeIdentifiers
import ZIPFoundation

extension UTType {
    static let contextSocialPost = UTType(
        exportedAs: "com.bryce.context.social-post",
        conformingTo: .archive
    )
}

struct SocialPostMetadata: Equatable, Sendable {
    let platform: String
    let sourceURL: URL
    let postID: String
    let authorDisplayName: String
    let authorHandle: String?
    let authorProfileURL: URL?
    let authorAvatarURL: URL?
    let text: String
    let postedAt: Date?
    let media: [SocialPostMediaReference]

    var displayTitle: String {
        guard let authorHandle, !authorHandle.isEmpty else { return authorDisplayName }
        if authorDisplayName.caseInsensitiveCompare(authorHandle) == .orderedSame {
            return "@\(authorHandle)"
        }
        return "\(authorDisplayName) (@\(authorHandle))"
    }
}

struct SocialPostArchiveDocument: Codable, Equatable, Sendable {
    struct Author: Codable, Equatable, Sendable {
        let displayName: String
        let handle: String?
        let profileURL: String?
        let avatarPath: String?
    }

    struct Media: Codable, Equatable, Identifiable, Sendable {
        let id: Int
        let kind: SocialPostMediaKind
        let path: String
        let sourceURL: String
        let contentTypeIdentifier: String
        let byteCount: Int64
        let width: Int?
        let height: Int?

        var aspectRatio: CGFloat? {
            guard let width, let height, width > 0, height > 0 else { return nil }
            return CGFloat(width) / CGFloat(height)
        }
    }

    let version: Int
    let platform: String
    let sourceURL: String
    let postID: String
    let author: Author
    let text: String
    let postedAt: Date?
    let media: [Media]
}

struct LoadedSocialPostArchive: Sendable {
    struct Media: Identifiable, Sendable {
        let metadata: SocialPostArchiveDocument.Media
        let fileURL: URL
        var extraction: SocialPostArchiveExtraction? = nil
        var remoteResources: SocialPostRemoteResources? = nil
        var id: Int { metadata.id }

        func preparedFileURL() async throws -> URL {
            try Task.checkCancellation()
            if let extraction { return try await extraction.prepare(path: metadata.path) }
            if let remoteResources { return try await remoteResources.file(for: fileURL) }
            return fileURL
        }

        func preparedPlaybackURL() async throws -> URL {
            if remoteResources != nil, metadata.kind != .photo { return fileURL }
            return try await preparedFileURL()
        }
    }

    let document: SocialPostArchiveDocument
    let avatarURL: URL?
    let media: [Media]
    let extractionRoot: URL
    var extraction: SocialPostArchiveExtraction? = nil
    var remoteResources: SocialPostRemoteResources? = nil

    func removeExtractedFiles() {
        try? FileManager.default.removeItem(at: extractionRoot)
    }
}

actor SocialPostRemoteResources {
    private var files: [URL: VaultDownloadedFile] = [:]
    private var tasks: [URL: Task<VaultDownloadedFile?, Never>] = [:]
    private var closed = false

    func file(for url: URL) async throws -> URL {
        guard !closed else { throw CancellationError() }
        if let file = files[url] { return file.url }
        let task = tasks[url] ?? Task {
            await VaultMediaDownloadService.download(from: url, headers: ["Referer": "https://x.com/"], maxAttempts: 1, allowsBackgroundTransfer: false)
        }
        tasks[url] = task
        guard let file = await task.value else { throw URLError(.cannotLoadFromNetwork) }
        tasks[url] = nil
        guard !closed else { file.remove(); throw CancellationError() }
        files[url] = file
        return file.url
    }

    func close() {
        closed = true
        tasks.values.forEach { $0.cancel() }
        tasks.removeAll()
        files.values.forEach { $0.remove() }
        files.removeAll()
    }
}

actor SocialPostArchiveExtraction {
    private let archiveURL: URL
    private let root: URL
    private var archive: Archive?
    private var preparedPaths: Set<String> = []
    private var isClosed = false

    init(archiveURL: URL, root: URL) {
        self.archiveURL = archiveURL
        self.root = root
    }

    func prepare(path: String) throws -> URL {
        try Task.checkCancellation()
        guard !isClosed else { throw CancellationError() }
        let destination = root.appendingPathComponent(path)
        if preparedPaths.contains(path) { return AnimatedGIFTranscoder.playableURL(for: destination) }
        let source = try archive ?? Archive(url: archiveURL, accessMode: .read)
        archive = source
        do {
            let url = try SocialPostArchiveService.extract(path: path, from: source, to: root, sourceURL: archiveURL)
            preparedPaths.insert(path)
            return AnimatedGIFTranscoder.playableURL(for: url)
        } catch {
            try? FileManager.default.removeItem(at: destination)
            throw error
        }
    }

    func close() {
        isClosed = true
        archive = nil
        preparedPaths.removeAll()
        try? FileManager.default.removeItem(at: root)
    }
}

enum SocialPostArchiveService {
    static let fileExtension = "contextpost"
    private static let manifestPath = "post.json"
    private static let maximumMediaCount = 128
    private static let maximumExpandedMediaBytes: UInt64 = 8 * 1_024 * 1_024 * 1_024
    private static let maximumAvatarBytes: UInt64 = 12 * 1_024 * 1_024

    private struct MediaSource: Sendable {
        let metadata: SocialPostArchiveDocument.Media
        let fileURL: URL
    }

    static func makeImportPayload(
        from tweet: TweetLinkMetadata,
        sourceURL: URL,
        capturedAt: Date? = nil
    ) async -> ImportPayload? {
        guard let postID = TweetMetadataService.statusID(in: sourceURL) else { return nil }
        let canonicalURL = tweet.sourceURL ?? canonicalXPostURL(from: sourceURL)
        let post = SocialPostMetadata(
            platform: "X",
            sourceURL: canonicalURL,
            postID: postID,
            authorDisplayName: tweet.author,
            authorHandle: tweet.handle,
            authorProfileURL: tweet.handle.flatMap { URL(string: "https://x.com/\($0)") },
            authorAvatarURL: tweet.avatarURL,
            text: tweet.text,
            postedAt: tweet.postedAt,
            media: tweet.media
        )
        return await makeImportPayload(
            from: post,
            capturedAt: capturedAt,
            requestHeaders: [
                "User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 Mobile/15E148",
                "Referer": sourceURL.absoluteString
            ]
        )
    }

    static func makeImportPayload(
        from post: SocialPostMetadata,
        capturedAt: Date? = nil,
        requestHeaders: [String: String] = [:],
        allowsPartialMedia: Bool = false
    ) async -> ImportPayload? {
        guard !post.postID.isEmpty else { return nil }
        let workspace = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextPostBuilds", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: workspace) }

            var sources: [MediaSource] = []
            var thumbnailData: Data?
            let prefetched = await downloadAll(post.media, headers: requestHeaders)
            defer { prefetched.forEach { $0?.remove() } }
            for (position, reference) in post.media.enumerated() {
                guard !Task.isCancelled else { return nil }
                let index = sources.count
                guard let downloaded = prefetched[position] else {
                    // Captured web pages list every image they render; one
                    // expired CDN URL should not discard the rest of the page.
                    if allowsPartialMedia { continue }
                    // Never label a partial bundle as a complete post archive.
                    return nil
                }

                var sourceFile = downloaded.url
                var byteCount = downloaded.byteCount
                var inferredType = UTType(filenameExtension: downloaded.url.pathExtension)
                    ?? (reference.kind == .photo ? .jpeg : .mpeg4Movie)
                if reference.kind == .animatedGIF {
                    // Saved as a silent looping movie so the viewer can scrub it
                    // like any other clip; hosts often hand out MP4 bytes under a
                    // .gif name, which only needs the right extension.
                    if VaultImageLoader.isAnimatedGIF(at: downloaded.url) {
                        let movie = workspace.appendingPathComponent("gif-\(index).mp4")
                        if await AnimatedGIFTranscoder.transcode(downloaded.url, to: movie),
                           let size = try? FileManager.default.attributesOfItem(atPath: movie.path)[.size] as? NSNumber {
                            sourceFile = movie
                            byteCount = size.int64Value
                            inferredType = .mpeg4Movie
                        }
                    } else if AnimatedGIFTranscoder.isMPEG4(at: downloaded.url) {
                        inferredType = .mpeg4Movie
                    }
                }
                let fileExtension = inferredType.preferredFilenameExtension
                    ?? (reference.kind == .photo ? "jpg" : "mp4")
                let relativePath = String(format: "media/%02d.%@", index + 1, fileExtension)
                let localURL = workspace.appendingPathComponent(relativePath)
                try FileManager.default.createDirectory(
                    at: localURL.deletingLastPathComponent(),
                    withIntermediateDirectories: true
                )
                try FileManager.default.copyItem(at: sourceFile, to: localURL)
                try applyFileProtection(to: localURL)

                if thumbnailData == nil, reference.kind != .video,
                   let image = UIImage(contentsOfFile: localURL.path) {
                    thumbnailData = image.preparingThumbnail(of: CGSize(width: 640, height: 640))?
                        .jpegData(compressionQuality: 0.82)
                }
                if thumbnailData == nil, reference.kind != .photo {
                    thumbnailData = VaultStore.videoThumbnailData(at: localURL)
                }

                let metadata = SocialPostArchiveDocument.Media(
                    id: index,
                    kind: reference.kind,
                    path: relativePath,
                    sourceURL: reference.url.absoluteString,
                    contentTypeIdentifier: inferredType.identifier,
                    byteCount: byteCount,
                    width: reference.width,
                    height: reference.height
                )
                sources.append(MediaSource(metadata: metadata, fileURL: localURL))
            }
            if allowsPartialMedia, !post.media.isEmpty, sources.isEmpty { return nil }

            if thumbnailData == nil,
               let remoteThumbnail = post.media.compactMap(\.thumbnailURL).first,
               let imageData = await fetchSmallImageData(from: remoteThumbnail, headers: requestHeaders),
               let image = UIImage(data: imageData) {
                thumbnailData = image.preparingThumbnail(of: CGSize(width: 640, height: 640))?
                    .jpegData(compressionQuality: 0.82)
            }

            let avatarData: Data? = if let avatarURL = post.authorAvatarURL {
                await fetchSmallImageData(from: avatarURL, headers: requestHeaders)
            } else {
                nil
            }
            // Text-only posts still archive: author, text, timestamp, and
            // source link are the content. Media-only importers can still
            // extract attachments separately from the saved archive.
            if sources.isEmpty {
                var textThumbnail: Data?
                if let avatarURL = post.authorAvatarURL,
                   let imageData = await fetchSmallImageData(from: avatarURL, headers: requestHeaders),
                   let image = UIImage(data: imageData) {
                    textThumbnail = image.preparingThumbnail(of: CGSize(width: 640, height: 640))?
                        .jpegData(compressionQuality: 0.82)
                }
                if textThumbnail == nil, let avatarData, let image = UIImage(data: avatarData) {
                    textThumbnail = image.preparingThumbnail(of: CGSize(width: 640, height: 640))?
                        .jpegData(compressionQuality: 0.82)
                }
                if textThumbnail != nil { thumbnailData = textThumbnail }
            }
            let handle = post.authorHandle?.trimmingCharacters(in: .whitespacesAndNewlines)
            let author = SocialPostArchiveDocument.Author(
                displayName: post.authorDisplayName,
                handle: handle,
                profileURL: post.authorProfileURL?.absoluteString,
                avatarPath: avatarData == nil ? nil : "author/avatar.jpg"
            )
            let document = SocialPostArchiveDocument(
                version: 1,
                platform: post.platform,
                sourceURL: post.sourceURL.absoluteString,
                postID: post.postID,
                author: author,
                text: post.text,
                postedAt: post.postedAt,
                media: sources.map(\.metadata)
            )
            let archiveData = try createArchiveData(
                document: document,
                mediaSources: sources,
                avatarData: avatarData
            )
            let safeHandle = sanitizedComponent(handle ?? "\(post.platform.lowercased())-post")
            return ImportPayload(
                data: archiveData,
                originalName: "\(safeHandle)-\(post.postID).\(fileExtension)",
                contentType: .contextSocialPost,
                kind: .document,
                capturedAt: capturedAt,
                sourceURL: post.sourceURL.absoluteString,
                displayTitle: post.displayTitle,
                displaySubtitle: post.text,
                thumbnailData: thumbnailData
            )
        } catch is CancellationError {
            return nil
        } catch {
            return nil
        }
    }

    /// Fetches every item with bounded parallelism, keeping the post's order.
    /// A gated or restricted item often keeps working on one CDN host while
    /// the preferred URL answers 403, so each walks every published encoding.
    private static func downloadAll(
        _ media: [SocialPostMediaReference],
        headers: [String: String],
        maxConcurrent: Int = 4
    ) async -> [VaultDownloadedFile?] {
        var results = [VaultDownloadedFile?](repeating: nil, count: media.count)
        await withTaskGroup(of: (Int, VaultDownloadedFile?).self) { group in
            var next = 0
            func enqueue() {
                guard next < media.count else { return }
                let position = next
                let reference = media[position]
                next += 1
                group.addTask {
                    for candidate in reference.downloadCandidates {
                        guard !Task.isCancelled else { return (position, nil) }
                        if let file = await VaultMediaDownloadService.download(
                            from: candidate,
                            headers: headers,
                            maxAttempts: candidate == reference.url ? 3 : 1
                        ) {
                            return (position, file)
                        }
                    }
                    return (position, nil)
                }
            }
            for _ in 0..<min(maxConcurrent, media.count) { enqueue() }
            for await (position, file) in group {
                results[position] = file
                enqueue()
            }
        }
        return results
    }

    static func loadArchive(at archiveURL: URL, extractMedia: Bool = true) throws -> LoadedSocialPostArchive {
        let archive = try Archive(url: archiveURL, accessMode: .read)
        guard let manifestEntry = archive[manifestPath], manifestEntry.type == .file else {
            throw ArchiveOpenError.missingManifest
        }
        var manifestData = Data()
        do {
            _ = try archive.extract(manifestEntry) { chunk in
                guard manifestData.count + chunk.count <= 2 * 1_024 * 1_024 else {
                    throw ArchiveOpenError.unreadableManifest
                }
                manifestData.append(chunk)
            }
        } catch let error as ArchiveOpenError {
            throw error
        } catch {
            throw ArchiveOpenError.unreadableManifest
        }
        let document: SocialPostArchiveDocument
        do {
            document = try decoder.decode(SocialPostArchiveDocument.self, from: manifestData)
        } catch {
            throw ArchiveOpenError.unreadableManifest
        }
        guard document.version == 1 else { throw ArchiveOpenError.unsupportedVersion(document.version) }
        try validateForOpening(document: document, in: archive, sourceURL: archiveURL)

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextPostPreviews", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
            let avatarURL = try document.author.avatarPath.map {
                try extract(path: $0, from: archive, to: root, sourceURL: archiveURL)
            }
            let extraction = extractMedia ? nil : SocialPostArchiveExtraction(archiveURL: archiveURL, root: root)
            let media = try document.media.map { item in
                LoadedSocialPostArchive.Media(
                    metadata: item,
                    fileURL: try extractMedia
                        ? extract(path: item.path, from: archive, to: root, sourceURL: archiveURL)
                        : root.appendingPathComponent(item.path),
                    extraction: extraction
                )
            }
            return LoadedSocialPostArchive(
                document: document,
                avatarURL: avatarURL,
                media: media,
                extractionRoot: root,
                extraction: extraction
            )
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
    }

    /// Re-encodes the photos and videos inside a saved post and writes a new
    /// bundle. Each item that cannot be re-encoded keeps its original bytes,
    /// and the bundle is kept only when it ends up smaller.
    static func reencodedArchiveResult(
        sourceURL: URL,
        choice: MediaCompressionChoice,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> MediaCompressionResult {
        let originalByteCount = Int64((try? sourceURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        let workingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextCompression", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workingDirectory, withIntermediateDirectories: true)
        var intermediates: [MediaCompressionResult] = []
        defer {
            intermediates.forEach(LargeMediaCompressionService.cleanup)
        }
        do {
            let loaded = try loadArchive(at: sourceURL)
            defer { loaded.removeExtractedFiles() }
            let mediaCount = max(1, loaded.media.count)
            var sources: [MediaSource] = []
            var changed = false
            for (position, item) in loaded.media.enumerated() {
                try Task.checkCancellation()
                onProgress?(Double(position) / Double(mediaCount))
                let fileURL = try await item.preparedFileURL()
                var reencoded: MediaCompressionResult?
                do {
                    let result = try await LargeMediaCompressionService.compressedURL(
                        for: LargeMediaCandidate(url: fileURL, byteCount: item.metadata.byteCount),
                        choice: choice
                    )
                    intermediates.append(result)
                    reencoded = result
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    reencoded = nil
                }
                guard let result = reencoded, result.usesCompressedFile else {
                    sources.append(MediaSource(metadata: item.metadata, fileURL: fileURL))
                    continue
                }
                changed = true
                let basePath = (item.metadata.path as NSString).deletingPathExtension
                let path = "\(basePath).\(result.url.pathExtension)"
                let metadata = SocialPostArchiveDocument.Media(
                    id: item.metadata.id,
                    kind: item.metadata.kind,
                    path: path,
                    sourceURL: item.metadata.sourceURL,
                    contentTypeIdentifier: result.contentType.identifier,
                    byteCount: result.outputByteCount,
                    width: item.metadata.width,
                    height: item.metadata.height
                )
                sources.append(MediaSource(metadata: metadata, fileURL: result.url))
            }
            guard changed else {
                return MediaCompressionResult(
                    url: sourceURL,
                    originalByteCount: originalByteCount,
                    outputByteCount: originalByteCount,
                    usesCompressedFile: false,
                    isTemporaryFile: false,
                    retentionReason: .alreadyOptimized
                )
            }
            let document = loaded.document
            let rewritten = SocialPostArchiveDocument(
                version: document.version,
                platform: document.platform,
                sourceURL: document.sourceURL,
                postID: document.postID,
                author: document.author,
                text: document.text,
                postedAt: document.postedAt,
                media: sources.map(\.metadata)
            )
            let avatarData = loaded.avatarURL.flatMap { try? Data(contentsOf: $0) }
            let data = try createArchiveData(document: rewritten, mediaSources: sources, avatarData: avatarData)
            let outputURL = workingDirectory.appendingPathComponent("post.\(fileExtension)")
            try data.write(to: outputURL, options: .atomic)
            try applyFileProtection(to: outputURL)
            let outputByteCount = Int64(data.count)
            guard outputByteCount > 0 else { throw CocoaError(.fileWriteUnknown) }
            onProgress?(1)
            guard outputByteCount < originalByteCount else {
                try? FileManager.default.removeItem(at: workingDirectory)
                return MediaCompressionResult(
                    url: sourceURL,
                    originalByteCount: originalByteCount,
                    outputByteCount: originalByteCount,
                    usesCompressedFile: false,
                    isTemporaryFile: false,
                    retentionReason: .outputNotSmaller
                )
            }
            return MediaCompressionResult(
                url: outputURL,
                originalByteCount: originalByteCount,
                outputByteCount: outputByteCount,
                usesCompressedFile: true,
                isTemporaryFile: true,
                retentionReason: nil
            )
        } catch {
            try? FileManager.default.removeItem(at: workingDirectory)
            throw error
        }
    }

    static func thumbnailData(forArchiveAt url: URL) -> Data? {
        do {
            let archive = try Archive(url: url, accessMode: .read)
            guard let manifestEntry = archive[manifestPath], manifestEntry.type == .file else { return nil }
            var manifestData = Data()
            _ = try archive.extract(manifestEntry) { chunk in
                guard manifestData.count + chunk.count <= 2 * 1_024 * 1_024 else { return }
                manifestData.append(chunk)
            }
            guard let document = try? decoder.decode(SocialPostArchiveDocument.self, from: manifestData) else {
                return nil
            }

            let tempRoot = FileManager.default.temporaryDirectory
                .appendingPathComponent("PostThumb-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tempRoot) }

            if let photoMedia = document.media.first(where: { $0.kind == .photo }) {
                if let photoURL = try? extract(path: photoMedia.path, from: archive, to: tempRoot, sourceURL: url),
                   let photoData = try? Data(contentsOf: photoURL),
                   let thumb = VaultImageLoader.thumbnailJPEGData(from: photoData) {
                    return thumb
                }
            }

            if let motionMedia = document.media.first(where: { $0.kind != .photo }),
               let extracted = try? extract(path: motionMedia.path, from: archive, to: tempRoot, sourceURL: url) {
                let motionURL = AnimatedGIFTranscoder.playableURL(for: extracted)
                if let thumb = VaultStore.videoThumbnailData(at: motionURL)
                    ?? VaultImageLoader.thumbnailJPEGData(at: motionURL) {
                    return thumb
                }
            }

            if let avatarPath = document.author.avatarPath {
                if let avatarURL = try? extract(path: avatarPath, from: archive, to: tempRoot, sourceURL: url),
                   let avatarData = try? Data(contentsOf: avatarURL),
                   let thumb = VaultImageLoader.thumbnailJPEGData(from: avatarData) {
                    return thumb
                }
            }

            return nil
        } catch {
            return nil
        }
    }

    static func createArchiveDataForTesting(
        document: SocialPostArchiveDocument,
        mediaFiles: [URL],
        avatarData: Data? = nil
    ) throws -> Data {
        guard mediaFiles.count == document.media.count else { throw CocoaError(.fileWriteInvalidFileName) }
        let sources = zip(document.media, mediaFiles).map { pair in
            MediaSource(metadata: pair.0, fileURL: pair.1)
        }
        return try createArchiveData(document: document, mediaSources: sources, avatarData: avatarData)
    }

    private static func createArchiveData(
        document: SocialPostArchiveDocument,
        mediaSources: [MediaSource],
        avatarData: Data?
    ) throws -> Data {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextPostArchives", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        let contentRoot = root.appendingPathComponent("contents", isDirectory: true)
        let archiveURL = root.appendingPathComponent("post.\(fileExtension)")
        try validate(
            document: document,
            mediaSources: mediaSources,
            avatarData: avatarData,
            sourceURL: archiveURL
        )
        try FileManager.default.createDirectory(at: contentRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let manifestURL = contentRoot.appendingPathComponent(manifestPath)
        try encoder.encode(document).write(to: manifestURL, options: [.atomic, .completeFileProtection])
        for source in mediaSources {
            guard safeRelativePath(source.metadata.path) else { throw VaultError.unreadableFile(source.fileURL) }
            let destination = contentRoot.appendingPathComponent(source.metadata.path)
            try FileManager.default.createDirectory(
                at: destination.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try FileManager.default.copyItem(at: source.fileURL, to: destination)
            try applyFileProtection(to: destination)
        }
        if let avatarPath = document.author.avatarPath, let avatarData {
            guard safeRelativePath(avatarPath) else { throw VaultError.unreadableFile(archiveURL) }
            let avatarURL = contentRoot.appendingPathComponent(avatarPath)
            try FileManager.default.createDirectory(
                at: avatarURL.deletingLastPathComponent(),
                withIntermediateDirectories: true
            )
            try avatarData.write(to: avatarURL, options: [.atomic, .completeFileProtection])
        }
        try FileManager.default.zipItem(at: contentRoot, to: archiveURL, shouldKeepParent: false)
        try applyFileProtection(to: archiveURL)
        // Copy the bytes while the working directory still exists: a mapped
        // read can outlive this file, and on device it reads back as zeros once
        // the bundle's protection class is raised, which stores a post that can
        // never open.
        let data = try Data(contentsOf: archiveURL)
        guard isCompleteBundleData(data) else { throw ArchiveOpenError.incompleteBundle }
        return data
    }

    /// The reader seeks to the bundle's end-of-central-directory record, so a
    /// payload that lost its index can never open. Verify the local header, the
    /// EOCD record, and a central-directory offset that lands inside the
    /// payload before the bundle is handed to the store.
    static func isCompleteBundleData(_ data: Data) -> Bool {
        let endOfCentralDirectory = Data([0x50, 0x4B, 0x05, 0x06])
        guard data.count > 22 else { return false }
        let tailLength = min(data.count, endOfCentralDirectorySearchBytes)
        let tailStart = data.index(data.endIndex, offsetBy: -tailLength)
        guard data.range(of: Data([0x50, 0x4B, 0x03, 0x04]))?.lowerBound == data.startIndex,
              let record = data.range(of: endOfCentralDirectory, options: .backwards, in: tailStart..<data.endIndex) else {
            return false
        }
        let recordOffset = data.distance(from: data.startIndex, to: record.lowerBound)
        guard data.count - recordOffset >= 22 else { return false }
        let offsetStart = data.index(record.lowerBound, offsetBy: 16)
        let directoryOffset = data[offsetStart..<data.index(offsetStart, offsetBy: 4)]
            .reversed()
            .reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        return recordOffset > 0 && Int(directoryOffset) < data.count
    }

    private static let endOfCentralDirectorySearchBytes = 65_558

    enum ArchiveOpenError: LocalizedError {
        case missingManifest
        case unreadableManifest
        case incompleteBundle
        case unsupportedVersion(Int)
        case missingEntry(String)
        case sizeMismatch(path: String, expected: Int64, actual: UInt64)
        case exceedsLimit(UInt64)
        case invalidAvatar
        case invalidPaths

        var errorDescription: String? {
            switch self {
            case .missingManifest:
                return "post.json is missing from this bundle."
            case .unreadableManifest:
                return "post.json could not be decoded."
            case .incompleteBundle:
                return "the bundle was stored without its index, so it cannot be read."
            case .unsupportedVersion(let version):
                return "unsupported bundle version " + String(version) + "."
            case .missingEntry(let path):
                return path + " is listed but missing from the bundle."
            case .sizeMismatch(let path, let expected, let actual):
                return path + " size mismatch (listed " + String(expected) + ", zipped " + String(actual) + ")."
            case .exceedsLimit(let bytes):
                return "bundle expands to " + String(bytes) + " bytes, over the limit."
            case .invalidAvatar:
                return "author avatar entry is invalid."
            case .invalidPaths:
                return "bundle paths are invalid."
            }
        }
    }

    /// Opening-time validation with specific errors so a bundle that fails
    /// to open says why instead of a generic failure.
    private static func validateForOpening(
        document: SocialPostArchiveDocument,
        in archive: Archive,
        sourceURL: URL
    ) throws {
        let mediaPaths: Set<String>
        do {
            mediaPaths = try validatedMediaPaths(in: document, sourceURL: sourceURL)
        } catch {
            throw ArchiveOpenError.invalidPaths
        }
        var expandedBytes: UInt64 = 0
        for item in document.media {
            guard let entry = archive[item.path], entry.type == .file else {
                throw ArchiveOpenError.missingEntry(item.path)
            }
            guard entry.uncompressedSize == UInt64(item.byteCount) else {
                throw ArchiveOpenError.sizeMismatch(path: item.path, expected: item.byteCount, actual: entry.uncompressedSize)
            }
            let (next, overflow) = expandedBytes.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow, next <= maximumExpandedMediaBytes else {
                throw ArchiveOpenError.exceedsLimit(entry.uncompressedSize)
            }
            expandedBytes = next
        }
        if let avatarPath = document.author.avatarPath {
            guard !mediaPaths.contains(avatarPath),
                  let entry = archive[avatarPath],
                  entry.type == .file,
                  entry.uncompressedSize <= maximumAvatarBytes else {
                throw ArchiveOpenError.invalidAvatar
            }
        }
    }

    /// Validates the manifest before extraction so malformed IDs, colliding
    /// paths, and misleading byte counts cannot turn a post preview into a
    /// partial archive or an unexpectedly large extraction.
    private static func validate(
        document: SocialPostArchiveDocument,
        in archive: Archive,
        sourceURL: URL
    ) throws {
        let mediaPaths = try validatedMediaPaths(in: document, sourceURL: sourceURL)
        var expandedBytes: UInt64 = 0
        for item in document.media {
            guard let entry = archive[item.path], entry.type == .file else {
                VaultPrivacyLog.warning("archive integrity: missing zip entry for \(VaultPrivacyLog.fileToken(item.path))", category: "social-archive")
                throw VaultError.unreadableFile(sourceURL)
            }
            guard entry.uncompressedSize == UInt64(item.byteCount) else {
                VaultPrivacyLog.warning("archive integrity: size mismatch for \(VaultPrivacyLog.fileToken(item.path)) — zip has \(entry.uncompressedSize), manifest declares \(item.byteCount)", category: "social-archive")
                throw VaultError.unreadableFile(sourceURL)
            }
            let (next, overflow) = expandedBytes.addingReportingOverflow(entry.uncompressedSize)
            guard !overflow, next <= maximumExpandedMediaBytes else {
                throw VaultError.unreadableFile(sourceURL)
            }
            expandedBytes = next
        }

        if let avatarPath = document.author.avatarPath {
            guard !mediaPaths.contains(avatarPath),
                  let entry = archive[avatarPath],
                  entry.type == .file,
                  entry.uncompressedSize <= maximumAvatarBytes else {
                throw VaultError.unreadableFile(sourceURL)
            }
        }
    }

    /// Applies the same invariants when Context itself creates an archive. This
    /// catches a bad provider payload before it can be labeled complete.
    private static func validate(
        document: SocialPostArchiveDocument,
        mediaSources: [MediaSource],
        avatarData: Data?,
        sourceURL: URL
    ) throws {
        _ = try validatedMediaPaths(in: document, sourceURL: sourceURL)
        guard mediaSources.count == document.media.count else {
            throw VaultError.unreadableFile(sourceURL)
        }

        var expandedBytes: UInt64 = 0
        for (item, source) in zip(document.media, mediaSources) {
            guard item == source.metadata,
                  let fileSize = try source.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  fileSize >= 0,
                  UInt64(fileSize) == UInt64(item.byteCount) else {
                throw VaultError.unreadableFile(source.fileURL)
            }
            let (next, overflow) = expandedBytes.addingReportingOverflow(UInt64(fileSize))
            guard !overflow, next <= maximumExpandedMediaBytes else {
                throw VaultError.unreadableFile(source.fileURL)
            }
            expandedBytes = next
        }
        if let avatarData, UInt64(avatarData.count) > maximumAvatarBytes {
            throw VaultError.unreadableFile(sourceURL)
        }
        if (document.author.avatarPath == nil) != (avatarData == nil) {
            throw VaultError.unreadableFile(sourceURL)
        }
    }

    private static func validatedMediaPaths(
        in document: SocialPostArchiveDocument,
        sourceURL: URL
    ) throws -> Set<String> {
        guard document.media.count <= maximumMediaCount else {
            throw VaultError.unreadableFile(sourceURL)
        }
        var ids = Set<Int>()
        var paths = Set<String>()
        for item in document.media {
            guard item.byteCount >= 0,
                  ids.insert(item.id).inserted,
                  paths.insert(item.path).inserted,
                  item.path != manifestPath,
                  safeRelativePath(item.path) else {
                throw VaultError.unreadableFile(sourceURL)
            }
        }
        if let avatarPath = document.author.avatarPath {
            guard avatarPath != manifestPath, safeRelativePath(avatarPath) else {
                throw VaultError.unreadableFile(sourceURL)
            }
        }
        return paths
    }

    fileprivate static func extract(
        path: String,
        from archive: Archive,
        to root: URL,
        sourceURL: URL
    ) throws -> URL {
        guard safeRelativePath(path), let entry = archive[path], entry.type == .file else {
            throw VaultError.unreadableFile(sourceURL)
        }
        let destination = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(
            at: destination.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        _ = try archive.extract(entry, to: destination)
        try applyFileProtection(to: destination)
        return destination
    }

    private static func safeRelativePath(_ path: String) -> Bool {
        !path.isEmpty
            && !path.hasPrefix("/")
            && !path.hasPrefix("\\")
            && !URL(fileURLWithPath: path).pathComponents.contains("..")
    }

    private static func canonicalXPostURL(from url: URL) -> URL {
        guard let statusID = TweetMetadataService.statusID(in: url) else { return url }
        let components = url.pathComponents.filter { $0 != "/" }
        guard let statusIndex = components.firstIndex(where: { $0.caseInsensitiveCompare("status") == .orderedSame }),
              statusIndex > 0,
              var canonical = URLComponents(string: "https://x.com") else { return url }
        canonical.path = "/\(components[statusIndex - 1])/status/\(statusID)"
        return canonical.url ?? url
    }

    private static func fetchSmallImageData(from url: URL, headers: [String: String]) async -> Data? {
        var request = URLRequest(url: url, cachePolicy: .returnCacheDataElseLoad, timeoutInterval: 20)
        request.setValue("image/avif,image/webp,image/*,*/*;q=0.8", forHTTPHeaderField: "Accept")
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              data.count <= 12 * 1_024 * 1_024 else { return nil }
        return data
    }

    private static func sanitizedComponent(_ value: String) -> String {
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_"))
        let result = value.unicodeScalars.map { allowed.contains($0) ? String($0) : "-" }.joined()
        return result.trimmingCharacters(in: CharacterSet(charactersIn: "-"))
    }

    private static func applyFileProtection(to url: URL) throws {
        try FileManager.default.setAttributes(
            [.protectionKey: FileProtectionType.complete],
            ofItemAtPath: url.path
        )
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()
}

enum AnimatedGIFTranscoder {
    private static let maximumDimension = 1_920.0

    static func isMPEG4(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        guard let header = try? handle.read(upToCount: 8), header.count == 8 else { return false }
        return header[4...7].elementsEqual("ftyp".utf8)
    }

    /// Posts archived before GIFs were transcoded can hold MP4 bytes named
    /// `.gif`, which AVFoundation refuses to open by extension.
    static func playableURL(for url: URL) -> URL {
        guard url.pathExtension.lowercased() == "gif", isMPEG4(at: url) else { return url }
        let movie = url.deletingPathExtension().appendingPathExtension("mp4")
        if !FileManager.default.fileExists(atPath: movie.path) {
            guard (try? FileManager.default.linkItem(at: url, to: movie)) != nil
                    || (try? FileManager.default.copyItem(at: url, to: movie)) != nil else { return url }
        }
        return movie
    }

    static func transcode(_ source: URL, to destination: URL) async -> Bool {
        guard let image = CGImageSourceCreateWithURL(source as CFURL, nil),
              CGImageSourceGetCount(image) > 1,
              let first = CGImageSourceCreateImageAtIndex(image, 0, nil) else { return false }
        // H.264 needs even dimensions; the cap bounds encoder memory.
        let scale = min(1, maximumDimension / Double(max(first.width, first.height)))
        let width = max(2, Int(Double(first.width) * scale) & ~1)
        let height = max(2, Int(Double(first.height) * scale) & ~1)

        try? FileManager.default.removeItem(at: destination)
        guard let writer = try? AVAssetWriter(outputURL: destination, fileType: .mp4) else { return false }
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height
        ])
        input.expectsMediaDataInRealTime = false
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { return false }
        writer.add(input)
        guard writer.startWriting() else { return false }
        writer.startSession(atSourceTime: .zero)

        var time = CMTime.zero
        for index in 0..<CGImageSourceGetCount(image) {
            guard !Task.isCancelled,
                  let frame = CGImageSourceCreateImageAtIndex(image, index, nil),
                  let buffer = pixelBuffer(from: adaptor.pixelBufferPool, drawing: frame, width: width, height: height) else {
                writer.cancelWriting()
                return false
            }
            while !input.isReadyForMoreMediaData {
                try? await Task.sleep(for: .milliseconds(5))
            }
            guard adaptor.append(buffer, withPresentationTime: time) else {
                writer.cancelWriting()
                return false
            }
            time = time + CMTime(seconds: frameDelay(of: image, at: index), preferredTimescale: 600)
        }
        input.markAsFinished()
        writer.endSession(atSourceTime: time)
        await writer.finishWriting()
        return writer.status == .completed
    }

    /// Browsers play GIF delays under 20 ms at 100 ms; match what people saw.
    private static func frameDelay(of image: CGImageSource, at index: Int) -> Double {
        let properties = CGImageSourceCopyPropertiesAtIndex(image, index, nil) as? [CFString: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        let delay = (gif?[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            ?? (gif?[kCGImagePropertyGIFDelayTime] as? Double)
            ?? 0.1
        return delay < 0.02 ? 0.1 : delay
    }

    private static func pixelBuffer(from pool: CVPixelBufferPool?, drawing frame: CGImage, width: Int, height: Int) -> CVPixelBuffer? {
        guard let pool else { return nil }
        var buffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer),
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.setFillColor(UIColor.black.cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.interpolationQuality = .high
        context.draw(frame, in: CGRect(x: 0, y: 0, width: width, height: height))
        return buffer
    }
}
