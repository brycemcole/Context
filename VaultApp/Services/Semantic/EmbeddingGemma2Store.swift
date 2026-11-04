import Foundation

/// Fetches EmbeddingGemma 2 straight from Google's Hugging Face repository.
/// Only the tensors Context runs are downloaded, using HTTP range requests
/// against the original `model.safetensors`; the audio tower is skipped.
enum EmbeddingGemma2Source {
    static let repository = "google/embeddinggemma-2"
    static let revision = "914f7f89142e33e77833254d9c9b90c3cef7303b"
    static let weightsByteCount: Int64 = 1_488_915_288

    static func url(_ file: String) -> URL {
        URL(string: "https://huggingface.co/\(repository)/resolve/\(revision)/\(file)")!
    }
}

enum EmbeddingGemma2Part: String, Sendable, CaseIterable {
    case text
    case vision

    var tensorPrefixes: [String] {
        switch self {
        case .text: ["language_model."]
        case .vision: ["embed_vision.", "vision_tower."]
        }
    }
}

struct EmbeddingGemma2TensorInfo: Sendable {
    var dtype: String
    var shape: [Int]
    var start: Int64
    var end: Int64
}

struct EmbeddingGemma2Header: Sendable {
    var dataOffset: Int64
    var tensors: [String: EmbeddingGemma2TensorInfo]

    init(json: Data, dataOffset: Int64) throws {
        guard let object = try JSONSerialization.jsonObject(with: json) as? [String: Any] else {
            throw EmbeddingGemma2Error.badHeader
        }
        var tensors: [String: EmbeddingGemma2TensorInfo] = [:]
        for (name, value) in object where name != "__metadata__" {
            guard let entry = value as? [String: Any],
                  let dtype = entry["dtype"] as? String,
                  let shape = entry["shape"] as? [Int],
                  let offsets = entry["data_offsets"] as? [NSNumber], offsets.count == 2 else {
                throw EmbeddingGemma2Error.badHeader
            }
            tensors[name] = EmbeddingGemma2TensorInfo(
                dtype: dtype, shape: shape, start: offsets[0].int64Value, end: offsets[1].int64Value
            )
        }
        self.dataOffset = dataOffset
        self.tensors = tensors
    }

    /// Contiguous byte spans (relative to the data section) covering a part.
    func spans(for part: EmbeddingGemma2Part) -> [ClosedRange<Int64>] {
        part.tensorPrefixes.compactMap { prefix in
            let matching = tensors.filter { $0.key.hasPrefix(prefix) }.values
            guard let low = matching.map(\.start).min(), let high = matching.map(\.end).max() else { return nil }
            return low...(high - 1)
        }
    }

    func byteCount(for part: EmbeddingGemma2Part) -> Int64 {
        spans(for: part).reduce(0) { $0 + Int64($1.count) }
    }
}

enum EmbeddingGemma2Error: LocalizedError {
    case badHeader
    case badResponse(Int)
    case incompleteDownload
    case missingTensor(String)
    case unavailable

    var errorDescription: String? {
        switch self {
        case .badHeader: "The model header could not be read."
        case .badResponse(let status): "Hugging Face returned HTTP \(status)."
        case .incompleteDownload: "The model download was incomplete."
        case .missingTensor(let name): "The model is missing \(name)."
        case .unavailable: "Smart search needs a device with a Metal GPU."
        }
    }
}

struct EmbeddingGemma2Store: Sendable {
    let directory: URL

    static var defaultDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        return base.appendingPathComponent("Models/EmbeddingGemma2-\(EmbeddingGemma2Source.revision.prefix(12))", isDirectory: true)
    }

    private var headerURL: URL { directory.appendingPathComponent("header.json") }
    private var headerOffsetURL: URL { directory.appendingPathComponent("header.offset") }
    var tokenizerFolder: URL { directory.appendingPathComponent("tokenizer", isDirectory: true) }

    func spanURL(_ span: ClosedRange<Int64>) -> URL {
        directory.appendingPathComponent("weights-\(span.lowerBound)-\(span.upperBound).bin")
    }

    func isInstalled(_ part: EmbeddingGemma2Part) -> Bool {
        guard let header = try? loadHeader() else { return false }
        if part == .text, !tokenizerInstalled { return false }
        return header.spans(for: part).allSatisfy { span in
            fileSize(spanURL(span)) == Int64(span.count)
        }
    }

    private var tokenizerInstalled: Bool {
        ["tokenizer.json", "tokenizer_config.json"].allSatisfy {
            FileManager.default.fileExists(atPath: tokenizerFolder.appendingPathComponent($0).path)
        }
    }

    func loadHeader() throws -> EmbeddingGemma2Header {
        let offsetText = try String(contentsOf: headerOffsetURL, encoding: .utf8)
        guard let offset = Int64(offsetText) else { throw EmbeddingGemma2Error.badHeader }
        return try EmbeddingGemma2Header(json: Data(contentsOf: headerURL), dataOffset: offset)
    }

    /// Downloads whatever the part still needs. `progress` receives 0...1.
    func install(_ part: EmbeddingGemma2Part, progress: @escaping @Sendable (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var resource = URLResourceValues()
        resource.isExcludedFromBackup = true
        var excluded = directory
        try? excluded.setResourceValues(resource)

        let header = try await fetchHeaderIfNeeded()
        var jobs: [(url: URL, range: ClosedRange<Int64>?, destination: URL, bytes: Int64)] = []
        if part == .text, !tokenizerInstalled {
            try FileManager.default.createDirectory(at: tokenizerFolder, withIntermediateDirectories: true)
            jobs.append((EmbeddingGemma2Source.url("tokenizer.json"), nil, tokenizerFolder.appendingPathComponent("tokenizer.json"), 32_170_510))
            jobs.append((EmbeddingGemma2Source.url("tokenizer_config.json"), nil, tokenizerFolder.appendingPathComponent("tokenizer_config.json"), 1_599))
        }
        for span in header.spans(for: part) where fileSize(spanURL(span)) != Int64(span.count) {
            let absolute = (span.lowerBound + header.dataOffset)...(span.upperBound + header.dataOffset)
            jobs.append((EmbeddingGemma2Source.url("model.safetensors"), absolute, spanURL(span), Int64(span.count)))
        }
        let total = max(jobs.reduce(Int64(0)) { $0 + $1.bytes }, 1)
        var finished: Int64 = 0
        progress(0)
        for job in jobs {
            let base = finished
            try await RangeDownload.run(url: job.url, range: job.range, destination: job.destination) { written in
                progress(min(Double(base + written) / Double(total), 1))
            }
            if let range = job.range, fileSize(job.destination) != Int64(range.count) {
                try? FileManager.default.removeItem(at: job.destination)
                throw EmbeddingGemma2Error.incompleteDownload
            }
            finished += job.bytes
        }
        progress(1)
    }

    func remove() throws {
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    var installedByteCount: Int64 {
        guard let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(0) { $0 + fileSize($1) }
            + ((try? FileManager.default.contentsOfDirectory(at: tokenizerFolder, includingPropertiesForKeys: nil)) ?? [])
                .reduce(0) { $0 + fileSize($1) }
    }

    private func fetchHeaderIfNeeded() async throws -> EmbeddingGemma2Header {
        if let header = try? loadHeader() { return header }
        let lengthBytes = try await RangeDownload.data(url: EmbeddingGemma2Source.url("model.safetensors"), range: 0...7)
        guard lengthBytes.count == 8 else { throw EmbeddingGemma2Error.badHeader }
        let length = lengthBytes.withUnsafeBytes { Int64(littleEndian: $0.loadUnaligned(as: Int64.self)) }
        guard length > 0, length < 16_000_000 else { throw EmbeddingGemma2Error.badHeader }
        let json = try await RangeDownload.data(url: EmbeddingGemma2Source.url("model.safetensors"), range: 8...(8 + length - 1))
        let header = try EmbeddingGemma2Header(json: json, dataOffset: 8 + length)
        try json.write(to: headerURL, options: .atomic)
        try String(8 + length).write(to: headerOffsetURL, atomically: true, encoding: .utf8)
        return header
    }

    private func fileSize(_ url: URL) -> Int64 {
        Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? -1)
    }
}

/// One URLSession download with byte progress, optionally limited to a range.
private final class RangeDownload: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destination: URL
    private let expectsRange: Bool
    private let onProgress: @Sendable (Int64) -> Void
    private var continuation: CheckedContinuation<Void, Error>?
    private var moveError: Error?
    private let lock = NSLock()

    private init(destination: URL, expectsRange: Bool, onProgress: @escaping @Sendable (Int64) -> Void) {
        self.destination = destination
        self.expectsRange = expectsRange
        self.onProgress = onProgress
    }

    static func request(url: URL, range: ClosedRange<Int64>?) -> URLRequest {
        var request = URLRequest(url: url)
        request.timeoutInterval = 60
        if let range { request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range") }
        return request
    }

    static func data(url: URL, range: ClosedRange<Int64>) async throws -> Data {
        let (data, response) = try await URLSession.shared.data(for: request(url: url, range: range))
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 206 else { throw EmbeddingGemma2Error.badResponse(status) }
        return data
    }

    static func run(url: URL, range: ClosedRange<Int64>?, destination: URL,
                    progress: @escaping @Sendable (Int64) -> Void) async throws {
        let download = RangeDownload(destination: destination, expectsRange: range != nil, onProgress: progress)
        let configuration = URLSessionConfiguration.default
        configuration.waitsForConnectivity = true
        configuration.timeoutIntervalForResource = 60 * 60 * 6
        let session = URLSession(configuration: configuration, delegate: download, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }
        let task = session.downloadTask(with: request(url: url, range: range))
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                download.lock.withLock { download.continuation = continuation }
                task.resume()
            }
        } onCancel: {
            task.cancel()
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        onProgress(totalBytesWritten)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        let status = (downloadTask.response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == (expectsRange ? 206 : 200) else {
            lock.withLock { moveError = EmbeddingGemma2Error.badResponse(status) }
            return
        }
        do {
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: location, to: destination)
        } catch {
            lock.withLock { moveError = error }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        let continuation = lock.withLock { () -> CheckedContinuation<Void, Error>? in
            defer { self.continuation = nil }
            return self.continuation
        }
        if let error = error ?? lock.withLock({ moveError }) {
            continuation?.resume(throwing: error)
        } else {
            continuation?.resume()
        }
    }
}
