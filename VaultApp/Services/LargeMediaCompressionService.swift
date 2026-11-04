import AVFoundation
import Foundation
import ImageIO
import UniformTypeIdentifiers
import VideoToolbox

enum VaultStorageOptimization {
    static let enabledDefaultsKey = VaultCrypto.compactEncodingDefaultsKey
    static let mediaQualityDefaultsKey = "storage.optimizationMediaQuality"
    static let libraryPassPendingDefaultsKey = "storage.optimizationLibraryPassPending"
    static let currentVersion = 1
    static let minimumPhotoByteCount: Int64 = 1_024 * 1_024
    static let minimumVideoByteCount: Int64 = 5 * 1_024 * 1_024
    static let minimumArchiveByteCount: Int64 = 1_024 * 1_024
    static let minimumDocumentByteCount: Int64 = 16 * 1_024

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    static func mediaQuality(defaults: UserDefaults = .standard) -> MediaCompressionChoice {
        let stored = defaults.string(forKey: mediaQualityDefaultsKey).flatMap(MediaCompressionChoice.init(rawValue:))
        return stored == nil || stored == .original ? .fullHD : stored!
    }

    /// Photos are queued for re-encoding on import only while optimization is
    /// on; videos keep honoring whatever the import flow requested.
    static func importCompressionChoice(kind: VaultItemKind, contentType: UTType? = nil, requested: MediaCompressionChoice?) -> MediaCompressionChoice? {
        guard requested != .original else { return nil }
        if isSocialPostArchive(contentType) {
            return isEnabled() ? requested ?? mediaQuality() : nil
        }
        switch kind {
        case .video: return requested ?? (isEnabled() ? mediaQuality() : nil)
        case .photo: return isEnabled() ? requested ?? mediaQuality() : nil
        default: return nil
        }
    }

    /// Non-media bodies imported with compact encoding are already optimal,
    /// so the library pass can skip them. Archive posts stay queued for re-encoding.
    static func importedVersion(kind: VaultItemKind, contentType: UTType? = nil) -> Int? {
        isEnabled() && kind != .photo && kind != .video && !isSocialPostArchive(contentType) ? currentVersion : nil
    }

    static func isSocialPostArchive(_ type: UTType?) -> Bool {
        type?.identifier == UTType.contextSocialPost.identifier
    }

    static func isPrecompressed(_ type: UTType) -> Bool {
        type.conforms(to: .image) || type.conforms(to: .audiovisualContent) || type.conforms(to: .archive)
    }
}

enum MediaCompressionChoice: String, CaseIterable, Identifiable, Codable, Sendable {
    case original
    case fullHD
    case HD

    static var storageDefault: MediaCompressionChoice {
        VaultStorageOptimization.isEnabled() ? VaultStorageOptimization.mediaQuality() : .fullHD
    }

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
    enum RetentionReason: Sendable {
        case requestedOriginal
        case outputNotSmaller
        case missingAudio
        case alreadyOptimized
    }

    /// Always points to an app-owned file that is safe to upload.
    let url: URL

    let originalByteCount: Int64
    let outputByteCount: Int64

    /// Indicates whether the returned file was re-encoded.
    let usesCompressedFile: Bool

    /// Indicates that the service owns this temporary file.
    let isTemporaryFile: Bool

    let retentionReason: RetentionReason?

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
    static let photoReviewThreshold: Int64 = 10 * 1_024 * 1_024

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
        choice: MediaCompressionChoice,
        onProgress: (@Sendable (Double) -> Void)? = nil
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
                isTemporaryFile: false,
                retentionReason: .requestedOriginal
            )
        }

        let contentType = (try? candidate.url.resourceValues(forKeys: [.contentTypeKey]).contentType)
            ?? UTType(filenameExtension: candidate.url.pathExtension)
        if contentType?.conforms(to: .image) == true {
            return try await compressedImageURL(
                sourceURL: candidate.url,
                originalByteCount: originalByteCount,
                choice: choice,
                onProgress: onProgress
            )
        }

        do {
            return try await transcodedVideoURL(
                sourceURL: candidate.url,
                originalByteCount: originalByteCount,
                target: VideoTarget(choice: choice),
                onProgress: onProgress
            )
        } catch CompressionError.unsupported where choice == .fullHD {
            // Falls through to the system HEVC preset for sources the manual
            // reader/writer pipeline cannot decode.
        }

        let asset = AVURLAsset(url: candidate.url)
        let exporter = try await videoExporter(
            asset: asset,
            requestedPreset: preset,
            originalByteCount: originalByteCount
        )

        guard let exporter else {
            return MediaCompressionResult(
                url: candidate.url,
                originalByteCount: originalByteCount,
                outputByteCount: originalByteCount,
                usesCompressedFile: false,
                isTemporaryFile: false,
                retentionReason: .outputNotSmaller
            )
        }

        let workingDirectory = try makeWorkingDirectory(
            named: "ContextCompression"
        )

        do {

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

            let states = exporter.states(updateInterval: 0.25)
            let progressTask = Task { [onProgress] in
                for await state in states {
                    guard case .exporting(let exportProgress) = state else { continue }
                    onProgress?(exportProgress.fractionCompleted)
                }
            }
            defer { progressTask.cancel() }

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
                    isTemporaryFile: false,
                    retentionReason: .missingAudio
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
                    isTemporaryFile: false,
                    retentionReason: .outputNotSmaller
                )
            }

            return MediaCompressionResult(
                url: destination,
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

    private static func compressedImageURL(
        sourceURL: URL,
        originalByteCount: Int64,
        choice: MediaCompressionChoice,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws -> MediaCompressionResult {
        let workingDirectory = try makeWorkingDirectory(named: "ContextCompression")
        do {
            let result = try await Task.detached(priority: .utility) {
                try compressImage(
                    at: sourceURL,
                    originalByteCount: originalByteCount,
                    choice: choice,
                    workingDirectory: workingDirectory,
                    onProgress: onProgress
                )
            }.value
            if !result.usesCompressedFile {
                try? FileManager.default.removeItem(at: workingDirectory)
            }
            return result
        } catch {
            try? FileManager.default.removeItem(at: workingDirectory)
            throw error
        }
    }

    private static func compressImage(
        at sourceURL: URL,
        originalByteCount: Int64,
        choice: MediaCompressionChoice,
        workingDirectory: URL,
        onProgress: (@Sendable (Double) -> Void)?
    ) throws -> MediaCompressionResult {
        guard let source = CGImageSourceCreateWithURL(sourceURL as CFURL, nil) else {
            throw CompressionError.unsupported
        }
        onProgress?(0.05)
        let maxPixelSize = choice == .fullHD ? 3_024 : 2_048
        let sourceProperties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let sourceLongEdge = max(
            sourceProperties[kCGImagePropertyPixelWidth] as? Int ?? .max,
            sourceProperties[kCGImagePropertyPixelHeight] as? Int ?? .max
        )
        let sourceType = CGImageSourceGetType(source).flatMap { UTType($0 as String) }
        // Animated images would collapse to their first frame, and a HEIC that
        // is already within the size cap would only lose quality.
        if CGImageSourceGetCount(source) > 1
            || (sourceType?.conforms(to: .heic) == true || sourceType?.conforms(to: .heif) == true) && sourceLongEdge <= maxPixelSize {
            return MediaCompressionResult(
                url: sourceURL,
                originalByteCount: originalByteCount,
                outputByteCount: originalByteCount,
                usesCompressedFile: false,
                isTemporaryFile: false,
                retentionReason: .alreadyOptimized
            )
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            throw CompressionError.unsupported
        }
        onProgress?(0.45)
        let outputType: UTType = supportsHEICEncoding ? .heic : hasAlpha(image) ? .png : .jpeg
        let destination = workingDirectory.appendingPathComponent(
            "compressed.\(outputType.preferredFilenameExtension ?? "heic")"
        )
        guard let destinationSource = CGImageDestinationCreateWithURL(
            destination as CFURL,
            outputType.identifier as CFString,
            1,
            nil
        ) else {
            throw CompressionError.unsupported
        }
        var properties = preservedImageMetadata(sourceProperties)
        if outputType != .png {
            properties[kCGImageDestinationLossyCompressionQuality] = choice == .fullHD ? 0.78 : 0.68
        }
        CGImageDestinationAddImage(destinationSource, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destinationSource) else {
            throw CompressionError.exportFailed("Image encoding did not finish.")
        }
        onProgress?(0.9)
        let outputByteCount = try fileSize(at: destination)
        guard outputByteCount > 0 else { throw CompressionError.emptyOutput }
        // Marginal savings are not worth a generation of lossy re-encoding.
        guard outputByteCount < originalByteCount * 9 / 10 else {
            return MediaCompressionResult(
                url: sourceURL,
                originalByteCount: originalByteCount,
                outputByteCount: originalByteCount,
                usesCompressedFile: false,
                isTemporaryFile: false,
                retentionReason: .outputNotSmaller
            )
        }
        onProgress?(1)
        return MediaCompressionResult(
            url: destination,
            originalByteCount: originalByteCount,
            outputByteCount: outputByteCount,
            usesCompressedFile: true,
            isTemporaryFile: true,
            retentionReason: nil
        )
    }

    private static let supportsHEICEncoding: Bool = {
        let identifiers = CGImageDestinationCopyTypeIdentifiers() as? [String] ?? []
        return identifiers.contains(UTType.heic.identifier)
    }()

    /// Keeps capture date, location and camera details. Orientation is reset
    /// because the thumbnail pass already applied the source transform.
    private static func preservedImageMetadata(_ source: [CFString: Any]) -> [CFString: Any] {
        var metadata: [CFString: Any] = [kCGImagePropertyOrientation: 1]
        for key in [kCGImagePropertyExifDictionary, kCGImagePropertyGPSDictionary, kCGImagePropertyIPTCDictionary] {
            if let value = source[key] { metadata[key] = value }
        }
        if var tiff = source[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            tiff[kCGImagePropertyTIFFOrientation] = 1
            metadata[kCGImagePropertyTIFFDictionary] = tiff
        }
        return metadata
    }

    private static func hasAlpha(_ image: CGImage) -> Bool {
        switch image.alphaInfo {
        case .first, .last, .premultipliedFirst, .premultipliedLast, .alphaOnly:
            true
        case .none, .noneSkipFirst, .noneSkipLast:
            false
        @unknown default:
            false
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

    private static func videoExporter(
        asset: AVAsset,
        requestedPreset: String,
        originalByteCount: Int64
    ) async throws -> AVAssetExportSession? {
        guard let requested = AVAssetExportSession(asset: asset, presetName: requestedPreset) else {
            throw CompressionError.unsupported
        }
        requested.shouldOptimizeForNetworkUse = true
        requested.canPerformMultiplePassesOverSourceMediaData = false
        let requestedEstimate = (try? await requested.estimatedOutputFileLengthInBytes) ?? 0
        if shouldBeginVideoExport(
            originalByteCount: originalByteCount,
            estimatedOutputByteCount: requestedEstimate
        ) {
            return requested
        }
        return nil
    }

    static func shouldBeginVideoExport(
        originalByteCount: Int64,
        estimatedOutputByteCount: Int64,
        allowUnknownEstimate: Bool = true
    ) -> Bool {
        guard originalByteCount > 0 else { return false }
        guard estimatedOutputByteCount > 0 else { return allowUnknownEstimate }
        return estimatedOutputByteCount <= originalByteCount * 95 / 100
    }

    struct VideoTarget: Sendable, Equatable {
        let longEdge: CGFloat
        let shortEdge: CGFloat
        let maxTotalBitRate: Double

        init(longEdge: CGFloat, shortEdge: CGFloat, maxTotalBitRate: Double) {
            self.longEdge = longEdge
            self.shortEdge = shortEdge
            self.maxTotalBitRate = maxTotalBitRate
        }

        init(choice: MediaCompressionChoice) {
            switch choice {
            case .HD: self.init(longEdge: 1_280, shortEdge: 720, maxTotalBitRate: 2_200_000)
            case .fullHD, .original: self.init(longEdge: 1_920, shortEdge: 1_080, maxTotalBitRate: 5_000_000)
            }
        }
    }

    private static func transcodedVideoURL(
        sourceURL: URL,
        originalByteCount: Int64,
        target: VideoTarget,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> MediaCompressionResult {
        let workingDirectory = try makeWorkingDirectory(named: "ContextCompression")
        let destination = workingDirectory.appendingPathComponent("compressed.mp4")
        do {
            let result = try await Task.detached(priority: .utility) {
                try await transcodeVideo(
                    sourceURL: sourceURL,
                    destination: destination,
                    originalByteCount: originalByteCount,
                    target: target,
                    onProgress: onProgress
                )
            }.value
            if !result.usesCompressedFile {
                try? FileManager.default.removeItem(at: workingDirectory)
            }
            return result
        } catch {
            try? FileManager.default.removeItem(at: workingDirectory)
            throw error
        }
    }

    private static func transcodeVideo(
        sourceURL: URL,
        destination: URL,
        originalByteCount: Int64,
        target: VideoTarget,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> MediaCompressionResult {
        let asset = AVURLAsset(url: sourceURL)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw CompressionError.unsupported
        }
        let duration = try await asset.load(.duration)
        let durationSeconds = duration.seconds
        guard durationSeconds.isFinite, durationSeconds > 0 else {
            throw CompressionError.unsupported
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let nominalFrameRate = try await videoTrack.load(.nominalFrameRate)
        let formatDescription = try await videoTrack.load(.formatDescriptions).first
        let dimensions = scaledDimensions(for: naturalSize, target: target)
        let audioTrack = try await asset.loadTracks(withMediaType: .audio).first
        let audioBitRate = audioTrack == nil ? 0 : 128_000
        let frameRate = max(1, Int(nominalFrameRate.rounded()))

        // Re-encoding a file that already fits the target would only stack
        // another generation of loss for little or no saving.
        let sourceBitRate = Double(originalByteCount) * 8 / durationSeconds
        let fitsTarget = abs(naturalSize.width) <= CGFloat(dimensions.width) + 2
            && abs(naturalSize.height) <= CGFloat(dimensions.height) + 2
        if fitsTarget, sourceBitRate <= maxTotalBitRate(for: target, frameRate: frameRate) * 1.15 {
            return MediaCompressionResult(
                url: sourceURL,
                originalByteCount: originalByteCount,
                outputByteCount: originalByteCount,
                usesCompressedFile: false,
                isTemporaryFile: false,
                retentionReason: .alreadyOptimized
            )
        }

        let videoBitRate = adaptiveVideoBitRate(
            originalByteCount: originalByteCount,
            durationSeconds: durationSeconds,
            audioBitRate: audioBitRate,
            target: target,
            frameRate: frameRate
        )
        let color = VideoColor(formatDescription)

        let writer = try AVAssetWriter(outputURL: destination, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = true
        let settings = try videoWriterSettings(
            writer: writer,
            dimensions: dimensions,
            bitRate: videoBitRate,
            frameRate: frameRate,
            color: color
        )

        let reader = try AVAssetReader(asset: asset)
        let videoOutput = AVAssetReaderTrackOutput(track: videoTrack, outputSettings: [
            kCVPixelBufferPixelFormatTypeKey as String: settings.isHDR
                ? kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
                : kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange,
            kCVPixelBufferWidthKey as String: dimensions.width,
            kCVPixelBufferHeightKey as String: dimensions.height
        ])
        videoOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(videoOutput) else { throw CompressionError.unsupported }
        reader.add(videoOutput)

        let videoInput = AVAssetWriterInput(mediaType: .video, outputSettings: settings.output)
        videoInput.transform = preferredTransform
        videoInput.expectsMediaDataInRealTime = false
        guard writer.canAdd(videoInput) else { throw CompressionError.unsupported }
        writer.add(videoInput)

        var audioOutput: AVAssetReaderTrackOutput?
        var audioInput: AVAssetWriterInput?
        if let audioTrack {
            let audioFormat = try await audioSettings(for: audioTrack)
            let output = AVAssetReaderTrackOutput(track: audioTrack, outputSettings: audioFormat.reader)
            output.alwaysCopiesSampleData = false
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioFormat.writer)
            input.expectsMediaDataInRealTime = false
            guard reader.canAdd(output), writer.canAdd(input) else {
                throw CompressionError.unsupported
            }
            reader.add(output)
            writer.add(input)
            audioOutput = output
            audioInput = input
        }

        var didFinishWriting = false
        defer {
            if !didFinishWriting {
                reader.cancelReading()
                writer.cancelWriting()
            }
        }

        guard writer.startWriting() else {
            throw CompressionError.exportFailed(writer.error?.localizedDescription ?? "Video writer could not start.")
        }
        guard reader.startReading() else {
            writer.cancelWriting()
            throw CompressionError.exportFailed(reader.error?.localizedDescription ?? "Video reader could not start.")
        }
        writer.startSession(atSourceTime: .zero)
        onProgress?(0.01)

        var videoFinished = false
        var audioFinished = audioOutput == nil
        while !videoFinished || !audioFinished {
            try Task.checkCancellation()
            if writer.status == .failed {
                reader.cancelReading()
                throw CompressionError.exportFailed(writer.error?.localizedDescription ?? "Video encoding failed.")
            }
            var advanced = false
            if !videoFinished, videoInput.isReadyForMoreMediaData {
                if let sample = videoOutput.copyNextSampleBuffer() {
                    guard videoInput.append(sample) else {
                        reader.cancelReading()
                        throw CompressionError.exportFailed(writer.error?.localizedDescription ?? "A video frame could not be encoded.")
                    }
                    let seconds = CMSampleBufferGetPresentationTimeStamp(sample).seconds
                    if seconds.isFinite {
                        onProgress?(min(0.98, max(0.01, seconds / durationSeconds)))
                    }
                } else {
                    videoInput.markAsFinished()
                    videoFinished = true
                }
                advanced = true
            }
            if !audioFinished, let audioOutput, let audioInput, audioInput.isReadyForMoreMediaData {
                if let sample = audioOutput.copyNextSampleBuffer() {
                    guard audioInput.append(sample) else {
                        reader.cancelReading()
                        throw CompressionError.exportFailed(writer.error?.localizedDescription ?? "Audio could not be encoded.")
                    }
                } else {
                    audioInput.markAsFinished()
                    audioFinished = true
                }
                advanced = true
            }
            if !advanced {
                try await Task.sleep(for: .milliseconds(2))
            }
        }

        guard reader.status == .completed else {
            writer.cancelWriting()
            throw CompressionError.exportFailed(reader.error?.localizedDescription ?? "Video reading did not finish.")
        }
        await writer.finishWriting()
        guard writer.status == .completed else {
            throw CompressionError.exportFailed(writer.error?.localizedDescription ?? "Video encoding did not finish.")
        }
        didFinishWriting = true
        let outputByteCount = try fileSize(at: destination)
        guard outputByteCount > 0 else { throw CompressionError.emptyOutput }
        guard outputByteCount < originalByteCount * 9 / 10 else {
            return MediaCompressionResult(
                url: sourceURL,
                originalByteCount: originalByteCount,
                outputByteCount: originalByteCount,
                usesCompressedFile: false,
                isTemporaryFile: false,
                retentionReason: .outputNotSmaller
            )
        }
        onProgress?(1)
        return MediaCompressionResult(
            url: destination,
            originalByteCount: originalByteCount,
            outputByteCount: outputByteCount,
            usesCompressedFile: true,
            isTemporaryFile: true,
            retentionReason: nil
        )
    }

    static func maxTotalBitRate(for target: VideoTarget, frameRate: Int) -> Double {
        frameRate > 40 ? target.maxTotalBitRate * 1.4 : target.maxTotalBitRate
    }

    static func adaptiveVideoBitRate(
        originalByteCount: Int64,
        durationSeconds: Double,
        audioBitRate: Int,
        target: VideoTarget,
        frameRate: Int = 30
    ) -> Int {
        let cap = maxTotalBitRate(for: target, frameRate: frameRate)
        guard originalByteCount > 0, durationSeconds.isFinite, durationSeconds > 0 else {
            return Int(cap * 0.8)
        }
        let sourceBitRate = Double(originalByteCount) * 8 / durationSeconds
        let targetTotalBitRate = min(cap, sourceBitRate * 0.6)
        return max(100_000, Int(targetTotalBitRate) - audioBitRate)
    }

    static func scaledDimensions(for naturalSize: CGSize, target: VideoTarget) -> (width: Int, height: Int) {
        let width = max(2, abs(naturalSize.width))
        let height = max(2, abs(naturalSize.height))
        let longEdge = max(width, height)
        let shortEdge = min(width, height)
        let scale = min(1, target.longEdge / longEdge, target.shortEdge / shortEdge)
        let scaledWidth = max(2, Int((width * scale).rounded(.down)) / 2 * 2)
        let scaledHeight = max(2, Int((height * scale).rounded(.down)) / 2 * 2)
        return (scaledWidth, scaledHeight)
    }

    struct VideoColor {
        let primaries: String?
        let transferFunction: String?
        let matrix: String?

        init(_ description: CMFormatDescription?) {
            func value(_ key: CFString) -> String? {
                description.flatMap { CMFormatDescriptionGetExtension($0, extensionKey: key) as? String }
            }
            primaries = value(kCMFormatDescriptionExtension_ColorPrimaries)
            transferFunction = value(kCMFormatDescriptionExtension_TransferFunction)
            matrix = value(kCMFormatDescriptionExtension_YCbCrMatrix)
        }

        var isHDR: Bool {
            transferFunction == kCMFormatDescriptionTransferFunction_ITU_R_2100_HLG as String
                || transferFunction == kCMFormatDescriptionTransferFunction_SMPTE_ST_2084_PQ as String
        }

        var writerProperties: [String: Any]? {
            guard let primaries, let transferFunction, let matrix else { return nil }
            return [
                AVVideoColorPrimariesKey: primaries,
                AVVideoTransferFunctionKey: transferFunction,
                AVVideoYCbCrMatrixKey: matrix
            ]
        }
    }

    /// HEVC roughly halves H.264's size at equal quality. HDR sources stay
    /// 10-bit HEVC; if that encoder is unavailable they are left untouched
    /// rather than tone-mapped badly.
    private static func videoWriterSettings(
        writer: AVAssetWriter,
        dimensions: (width: Int, height: Int),
        bitRate: Int,
        frameRate: Int,
        color: VideoColor
    ) throws -> (output: [String: Any], isHDR: Bool) {
        func settings(codec: AVVideoCodecType, profile: String, colorProperties: [String: Any]?) -> [String: Any] {
            var output: [String: Any] = [
                AVVideoCodecKey: codec,
                AVVideoWidthKey: dimensions.width,
                AVVideoHeightKey: dimensions.height,
                AVVideoScalingModeKey: AVVideoScalingModeResizeAspect,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitRate,
                    AVVideoExpectedSourceFrameRateKey: frameRate,
                    AVVideoMaxKeyFrameIntervalKey: frameRate * 2,
                    AVVideoProfileLevelKey: profile
                ]
            ]
            if let colorProperties { output[AVVideoColorPropertiesKey] = colorProperties }
            return output
        }
        let hevc = settings(
            codec: .hevc,
            profile: (color.isHDR ? kVTProfileLevel_HEVC_Main10_AutoLevel : kVTProfileLevel_HEVC_Main_AutoLevel) as String,
            colorProperties: color.writerProperties
        )
        if writer.canApply(outputSettings: hevc, forMediaType: .video) {
            return (hevc, color.isHDR)
        }
        guard !color.isHDR else { throw CompressionError.unsupported }
        return (settings(codec: .h264, profile: AVVideoProfileLevelH264HighAutoLevel, colorProperties: color.writerProperties), false)
    }

    private static func audioSettings(
        for track: AVAssetTrack
    ) async throws -> (reader: [String: Any], writer: [String: Any]) {
        let descriptions = try await track.load(.formatDescriptions)
        guard
            let description = descriptions.first,
            let stream = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee
        else {
            throw CompressionError.unsupported
        }
        let channels = max(1, min(2, Int(stream.mChannelsPerFrame)))
        let sampleRate = max(32_000, min(48_000, Int(stream.mSampleRate.rounded())))
        return (
            reader: [
                AVFormatIDKey: kAudioFormatLinearPCM,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels,
                AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false,
                AVLinearPCMIsBigEndianKey: false,
                AVLinearPCMIsNonInterleaved: false
            ],
            writer: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVEncoderBitRateKey: 128_000,
                AVSampleRateKey: sampleRate,
                AVNumberOfChannelsKey: channels
            ]
        )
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
                "This media item can't be compressed at the selected quality."

            case .emptyInput:
                "The selected media item is empty."

            case .emptyOutput:
                "The media compressor produced an empty file."

            case .missingOutput:
                "The media compressor completed without creating a file."

            case let .sourceAccessFailed(message):
                "The selected media item couldn't be accessed: \(message)"

            case let .exportFailed(message):
                "Media compression failed: \(message)"
            }
        }
    }
}
