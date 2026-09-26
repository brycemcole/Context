import Foundation
import UniformTypeIdentifiers

struct VaultDownloadedFile: Sendable {
    let url: URL
    let byteCount: Int64

    func remove() {
        try? FileManager.default.removeItem(at: url.deletingLastPathComponent())
    }
}

enum VaultMediaDownloadService {
    /// Files at or above this size use the background session, where the
    /// system keeps the transfer alive after Context is suspended. Smaller
    /// fetches stay on the foreground session, which has lower latency and
    /// avoids background-session scheduling overhead.
    static let backgroundTransferThreshold: Int64 = 8 * 1024 * 1024

    static func download(
        from url: URL,
        headers: [String: String] = [:],
        maxAttempts: Int = 3,
        allowsBackgroundTransfer: Bool = true,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> VaultDownloadedFile? {
        guard maxAttempts > 0 else { return nil }
        var retryDelay: Duration?

        if allowsBackgroundTransfer,
           await expectedSizeExceedsBackgroundThreshold(url: url, headers: headers) {
            if let file = await backgroundDownload(from: url, headers: headers, onProgress: onProgress) {
                return file
            }
            // Fall through to the foreground path if the background session
            // could not complete the transfer.
        }

        for attempt in 0..<maxAttempts {
            if let retryDelay {
                do {
                    try await Task.sleep(for: retryDelay)
                } catch {
                    return nil
                }
            }
            guard !Task.isCancelled else { return nil }

            do {
                var request = URLRequest(url: url)
                request.timeoutInterval = 30
                headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
                let result = await VaultBackgroundDownloader.foreground.download(request, onProgress: onProgress)
                guard !Task.isCancelled else { return nil }
                guard case .success(let completion) = result else {
                    guard attempt + 1 < maxAttempts else { return nil }
                    retryDelay = .seconds(Double(1 << attempt))
                    continue
                }
                guard let http = completion.response else { return nil }
                guard (200..<300).contains(http.statusCode) else {
                    guard attempt + 1 < maxAttempts else { return nil }
                    if http.statusCode == 429 {
                        let retryAfter = http.value(forHTTPHeaderField: "Retry-After").flatMap(Double.init) ?? 3
                        retryDelay = .seconds(max(3, retryAfter))
                        continue
                    }
                    guard http.statusCode == 408 || (500..<600).contains(http.statusCode) else { return nil }
                    retryDelay = .seconds(Double(1 << attempt))
                    continue
                }
                if let mimeType = completion.response?.mimeType?.lowercased(),
                   mimeType.contains("text/html") || mimeType.contains("application/json") {
                    return nil
                }

                let temporaryURL = completion.fileURL
                let size = Int64((try? temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                guard size > 0 else { continue }

                let directory = temporaryURL.deletingLastPathComponent()
                let responseExtension = completion.response?.suggestedFilename
                    .map { URL(fileURLWithPath: $0).pathExtension }
                    .flatMap { $0.isEmpty ? nil : $0 }
                let mimeExtension = completion.response?.mimeType
                    .flatMap { UTType(mimeType: $0) }?
                    .preferredFilenameExtension
                let sourceExtension = url.pathExtension.isEmpty ? nil : url.pathExtension
                let fileExtension = responseExtension ?? mimeExtension ?? sourceExtension ?? "mp4"
                let destination = directory.appendingPathComponent("download.\(fileExtension)")
                do {
                    if destination != temporaryURL {
                        try? FileManager.default.removeItem(at: destination)
                        try FileManager.default.moveItem(at: temporaryURL, to: destination)
                    }
                    try FileManager.default.setAttributes(
                        [.protectionKey: FileProtectionType.complete],
                        ofItemAtPath: destination.path
                    )
                    return VaultDownloadedFile(url: destination, byteCount: size)
                } catch {
                    try? FileManager.default.removeItem(at: directory)
                    throw error
                }
            } catch {
                if attempt + 1 >= maxAttempts {
                    VaultPrivacyLog.failure("download failed after \(attempt + 1) attempts", error: error, category: "download")
                }
                guard attempt + 1 < maxAttempts else { return nil }
                retryDelay = .seconds(Double(1 << attempt))
            }
        }
        return nil
    }

    /// Asks for the content length without fetching the body, so only genuinely
    /// large transfers pay for the background session.
    private static func expectedSizeExceedsBackgroundThreshold(
        url: URL,
        headers: [String: String]
    ) async -> Bool {
        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.timeoutInterval = 15
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode) else { return false }
        let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init)
            ?? http.expectedContentLength
        return length >= backgroundTransferThreshold
    }

    private static func backgroundDownload(
        from url: URL,
        headers: [String: String],
        onProgress: (@Sendable (Double) -> Void)?
    ) async -> VaultDownloadedFile? {
        var request = URLRequest(url: url)
        headers.forEach { request.setValue($0.value, forHTTPHeaderField: $0.key) }
        let result = await VaultBackgroundDownloader.shared.download(request, onProgress: onProgress)
        guard case .success(let completion) = result else { return nil }

        guard let http = completion.response, (200..<300).contains(http.statusCode) else {
            try? FileManager.default.removeItem(at: completion.fileURL.deletingLastPathComponent())
            return nil
        }
        if let mimeType = http.mimeType?.lowercased(),
           mimeType.contains("text/html") || mimeType.contains("application/json") {
            try? FileManager.default.removeItem(at: completion.fileURL.deletingLastPathComponent())
            return nil
        }
        let size = Int64((try? completion.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
        guard size > 0 else {
            try? FileManager.default.removeItem(at: completion.fileURL.deletingLastPathComponent())
            return nil
        }
        return VaultDownloadedFile(url: completion.fileURL, byteCount: size)
    }
}
