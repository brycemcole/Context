import AVFoundation
import Foundation
import UniformTypeIdentifiers

enum MediaCompressionChoice: String, CaseIterable, Identifiable {
    case original
    case fullHD
    case HD

    static let storageDefault: MediaCompressionChoice = .fullHD

    var id: String { rawValue }

    var title: String {
        switch self {
        case .original:
            "Keep Original"
        case .fullHD:
            "1080p"
        case .HD:
            "720p"
        }
    }

    var preset: String? {
        switch self {
        case .original:
            nil
        case .fullHD:
            AVAssetExportPresetHEVC1920x1080
        case .HD:
            AVAssetExportPreset1280x720
        }
    }

    /// Display estimate only. AVAssetExportSession doesn't guarantee this ratio.
    var estimatedRatio: Double {
        switch self {
        case .original:
            1.0
        case .fullHD:
            0.62
        case .HD:
            0.34
        }
    }

    func estimatedOutputBytes(from originalByteCount: Int64) -> Int64 {
        let originalByteCount = max(0, originalByteCount)
        return Int64(Double(originalByteCount) * estimatedRatio)
    }

    func estimatedSavingsBytes(from originalByteCount: Int64) -> Int64 {
        max(
            0,
            originalByteCount - estimatedOutputBytes(from: originalByteCount)
        )
    }
}

struct LargeMediaCandidate: Identifiable, Hashable {
    let url: URL
    let byteCount: Int64

    var id: URL { url }
    var name: String { url.lastPathComponent }

    func estimatedBytes(for choice: MediaCompressionChoice) -> Int64 {
        choice.estimatedOutputBytes(from: byteCount)
    }
}

struct MediaCompressionResult: Sendable {
    /// Always points to an app-owned file that is safe to upload.
    let url: URL

    let originalByteCount: Int64
    let outputByteCount: Int64

    /// Indicates whether the returned file was re-encoded.
    let usesCompressedFile: Bool

    /// Indicates that the service owns this temporary file.
    let isTemporaryFile: Bool

    var bytesSaved: Int64 {
        max(0, originalByteCount - outputByteCount)
    }

    var contentType: UTType {
        switch url.pathExtension.lowercased() {
        case "mp4", "m4v":
            .mpeg4Movie
        case "mov":
            .quickTimeMovie
        default:
            UTType(filenameExtension: url.pathExtension) ?? .data
        }
    }
}

struct CompressedMediaDataResult: Sendable {
    let data: Data
    let contentType: UTType
    let bytesSaved: Int64
}

final class MediaImportLease: @unchecked Sendable {
    let urls: [URL]
    private let lock = NSLock()
    private var accessedURLs: [URL]
    private var isClosed = false

    init(urls: [URL]) {
        self.urls = urls
        self.accessedURLs = urls.filter { $0.startAccessingSecurityScopedResource() }
    }

    func close() {
        lock.lock()
        guard !isClosed else { lock.unlock(); return }
        isClosed = true
        let urlsToClose = accessedURLs
        accessedURLs.removeAll()
        lock.unlock()
        for url in urlsToClose { url.stopAccessingSecurityScopedResource() }
    }

    deinit { close() }
}

enum LargeMediaCompressionService {
    static let reviewThreshold: Int64 = 100 * 1_024 * 1_024

    static func cleanupAbandonedWork() {
        for name in ["ContextImports", "ContextCompression", "ContextCompressionInput", "VaultPreviews", "VaultThumbnails"] {
            try? FileManager.default.removeItem(at: FileManager.default.temporaryDirectory.appendingPathComponent(name, isDirectory: true))
        }
    }

    // MARK: - Candidate discovery

    static func candidate(for url: URL) -> LargeMediaCandidate? {
        compressionCandidate(
            for: url,
            minimumByteCount: reviewThreshold
        )
    }

    static func compressionCandidate(
        for url: URL,
        minimumByteCount: Int64 = 1
    ) -> LargeMediaCandidate? {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        guard
            let values = try? url.resourceValues(
                forKeys: [
                    .fileSizeKey,
                    .contentTypeKey,
                    .isRegularFileKey
                ]
            ),
            values.isRegularFile != false
        else {
            return nil
        }

        let size = Int64(values.fileSize ?? 0)

        guard size >= minimumByteCount else {
            return nil
        }

        let inferredType =
            values.contentType ??
            UTType(filenameExtension: url.pathExtension)

        guard
            inferredType?.conforms(to: .movie) == true ||
            inferredType?.conforms(to: .video) == true
        else {
            return nil
        }

        return LargeMediaCandidate(
            url: url,
            byteCount: size
        )
    }

    // MARK: - URL compression

    /// Produces an app-owned temporary URL suitable for immediate uploading.
    ///
    /// Even when `choice == .original`, the selected file is copied into the
    /// app's temporary directory so security-scoped access doesn't expire
    /// before the uploader reads it.
    static func compressedURL(
        for candidate: LargeMediaCandidate,
        choice: MediaCompressionChoice
    ) async throws -> MediaCompressionResult {
        let didAccess = candidate.url.startAccessingSecurityScopedResource()
        defer { if didAccess { candidate.url.stopAccessingSecurityScopedResource() } }
        let originalByteCount = try fileSize(at: candidate.url)
        guard originalByteCount > 0 else { throw CompressionError.emptyInput }

        guard let preset = choice.preset else {
            return MediaCompressionResult(
                url: candidate.url,
                originalByteCount: originalByteCount,
                outputByteCount: originalByteCount,
                usesCompressedFile: false,
                isTemporaryFile: false
            )
        }

        let workingDirectory = try makeWorkingDirectory(
            named: "ContextCompression"
        )

        do {
            let asset = AVURLAsset(url: candidate.url)

            guard let exporter = AVAssetExportSession(
                asset: asset,
                presetName: preset
            ) else {
                throw CompressionError.unsupported
            }

            exporter.shouldOptimizeForNetworkUse = true
            // A second source pass materially increases time, thermal load and
            // battery use for marginal savings on this archival preset.
            exporter.canPerformMultiplePassesOverSourceMediaData = false
            exporter.directoryForTemporaryFiles = workingDirectory

            let outputFileType = try preferredOutputType(for: exporter)
            let destination = workingDirectory.appendingPathComponent(
                "compressed.\(fileExtension(for: outputFileType))"
            )

            if FileManager.default.fileExists(atPath: destination.path) {
                try FileManager.default.removeItem(at: destination)
            }

            do {
                try await exporter.export(
                    to: destination,
                    as: outputFileType
                )
            } catch is CancellationError {
                exporter.cancelExport()
                throw CancellationError()
            } catch {
                throw CompressionError.exportFailed(
                    error.localizedDescription
                )
            }

            guard FileManager.default.fileExists(atPath: destination.path) else {
                throw CompressionError.missingOutput
            }

            let outputByteCount = try fileSize(at: destination)

            guard outputByteCount > 0 else {
                throw CompressionError.emptyOutput
            }

            let sourceHasAudio = try await !asset.loadTracks(
                withMediaType: .audio
            ).isEmpty
            let compressedAsset = AVURLAsset(url: destination)
            let outputHasAudio = try await !compressedAsset.loadTracks(
                withMediaType: .audio
            ).isEmpty

            // Never replace an audible original with a silent transcode. If
            // an exporter cannot carry the source audio track, retain the
            // staged original instead.
            guard preservesRequiredAudio(
                sourceHasAudio: sourceHasAudio,
                outputHasAudio: outputHasAudio
            ) else {
                try? FileManager.default.removeItem(at: workingDirectory)
                return MediaCompressionResult(
                    url: candidate.url,
                    originalByteCount: originalByteCount,
                    outputByteCount: originalByteCount,
                    usesCompressedFile: false,
                    isTemporaryFile: false
                )
            }

            /*
             If AVFoundation's output is not smaller, keep the staged original.

             This still returns an app-owned temporary URL, rather than the
             security-scoped file-provider URL.
             */
            guard outputByteCount < originalByteCount else {
                try? FileManager.default.removeItem(at: workingDirectory)

                return MediaCompressionResult(
                    url: candidate.url,
                    originalByteCount: originalByteCount,
                    outputByteCount: originalByteCount,
                    usesCompressedFile: false,
                    isTemporaryFile: false
                )
            }

            return MediaCompressionResult(
                url: destination,
                originalByteCount: originalByteCount,
                outputByteCount: outputByteCount,
                usesCompressedFile: true,
                isTemporaryFile: true
            )
        } catch {
            try? FileManager.default.removeItem(at: workingDirectory)
            throw error
        }
    }

    /// Keeps the temporary file alive for the complete upload operation and
    /// removes it afterward.
    static func withPreparedMediaURL<T>(
        for candidate: LargeMediaCandidate,
        choice: MediaCompressionChoice,
        operation: (MediaCompressionResult) async throws -> T
    ) async throws -> T {
        let result = try await compressedURL(
            for: candidate,
            choice: choice
        )

        defer {
            cleanup(result)
        }

        return try await operation(result)
    }

    static func cleanup(_ result: MediaCompressionResult) {
        guard result.isTemporaryFile else {
            return
        }

        let workingDirectory = result.url.deletingLastPathComponent()
        try? FileManager.default.removeItem(at: workingDirectory)
    }

    // MARK: - Data compression

    static func compressedVideoData(
        _ data: Data,
        contentType: UTType,
        originalName: String,
        choice: MediaCompressionChoice = .storageDefault
    ) async throws -> CompressedMediaDataResult {
        guard !data.isEmpty else {
            throw CompressionError.emptyInput
        }

        guard choice != .original else {
            return CompressedMediaDataResult(
                data: data,
                contentType: contentType,
                bytesSaved: 0
            )
        }

        let inputDirectory = try makeWorkingDirectory(
            named: "ContextCompressionInput"
        )

        defer {
            try? FileManager.default.removeItem(at: inputDirectory)
        }

        let suppliedExtension =
            URL(fileURLWithPath: originalName).pathExtension

        let fallbackExtension =
            contentType.preferredFilenameExtension ?? "mov"

        let sourceExtension =
            suppliedExtension.isEmpty
            ? fallbackExtension
            : suppliedExtension

        let source = inputDirectory.appendingPathComponent(
            "source.\(sourceExtension)"
        )

        /*
         Avoid completeFileProtection here. If the app backgrounds or the
         device locks during export, complete protection can make the source
         unreadable while AVFoundation is still processing it.
         */
        try data.write(
            to: source,
            options: [.atomic]
        )

        let candidate = LargeMediaCandidate(
            url: source,
            byteCount: Int64(data.count)
        )

        let result = try await compressedURL(
            for: candidate,
            choice: choice
        )

        defer {
            cleanup(result)
        }

        guard result.usesCompressedFile else {
            return CompressedMediaDataResult(
                data: data,
                contentType: contentType,
                bytesSaved: 0
            )
        }

        let compressedData = try Data(
            contentsOf: result.url,
            options: [.mappedIfSafe]
        )

        guard !compressedData.isEmpty else {
            throw CompressionError.emptyOutput
        }

        return CompressedMediaDataResult(
            data: compressedData,
            contentType: result.contentType,
            bytesSaved: result.bytesSaved
        )
    }

    // MARK: - File staging

    private static func makeWorkingDirectory(
        named name: String
    ) throws -> URL {
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(name, isDirectory: true)
            .appendingPathComponent(
                UUID().uuidString,
                isDirectory: true
            )

        try FileManager.default.createDirectory(
            at: directory,
            withIntermediateDirectories: true
        )

        return directory
    }

    /// Copies an imported/file-provider URL into the app's temporary directory.
    private static func stageSourceFile(
        _ sourceURL: URL,
        in workingDirectory: URL
    ) throws -> URL {
        let didAccess = sourceURL.startAccessingSecurityScopedResource()

        defer {
            if didAccess {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let sourceExtension = sourceURL.pathExtension.isEmpty
            ? "mov"
            : sourceURL.pathExtension

        let stagedURL = workingDirectory.appendingPathComponent(
            "original.\(sourceExtension)"
        )

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        var copyError: Error?

        coordinator.coordinate(
            readingItemAt: sourceURL,
            options: [],
            error: &coordinationError
        ) { coordinatedURL in
            do {
                if FileManager.default.fileExists(
                    atPath: stagedURL.path
                ) {
                    try FileManager.default.removeItem(at: stagedURL)
                }

                try FileManager.default.copyItem(
                    at: coordinatedURL,
                    to: stagedURL
                )
            } catch {
                copyError = error
            }
        }

        if let coordinationError {
            throw CompressionError.sourceAccessFailed(
                coordinationError.localizedDescription
            )
        }

        if let copyError {
            throw CompressionError.sourceAccessFailed(
                copyError.localizedDescription
            )
        }

        guard FileManager.default.fileExists(atPath: stagedURL.path) else {
            throw CompressionError.sourceAccessFailed(
                "The selected file couldn't be copied into the app."
            )
        }

        return stagedURL
    }

    private static func preferredOutputType(
        for exporter: AVAssetExportSession
    ) throws -> AVFileType {
        if exporter.supportedFileTypes.contains(.mp4) {
            return .mp4
        }

        if exporter.supportedFileTypes.contains(.mov) {
            return .mov
        }

        throw CompressionError.unsupported
    }

    private static func fileExtension(
        for type: AVFileType
    ) -> String {
        type == .mp4 ? "mp4" : "mov"
    }

    static func preservesRequiredAudio(
        sourceHasAudio: Bool,
        outputHasAudio: Bool
    ) -> Bool {
        !sourceHasAudio || outputHasAudio
    }

    private static func fileSize(at url: URL) throws -> Int64 {
        let values = try url.resourceValues(
            forKeys: [.fileSizeKey]
        )

        return Int64(values.fileSize ?? 0)
    }

    enum CompressionError: LocalizedError {
        case unsupported
        case emptyInput
        case emptyOutput
        case missingOutput
        case sourceAccessFailed(String)
        case exportFailed(String)

        var errorDescription: String? {
            switch self {
            case .unsupported:
                "This video can't be exported at the selected resolution."

            case .emptyInput:
                "The selected video is empty."

            case .emptyOutput:
                "The video exporter produced an empty file."

            case .missingOutput:
                "The video exporter completed without creating a file."

            case let .sourceAccessFailed(message):
                "The selected video couldn't be accessed: \(message)"

            case let .exportFailed(message):
                "Video compression failed: \(message)"
            }
        }
    }
}
