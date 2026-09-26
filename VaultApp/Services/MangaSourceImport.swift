import CryptoKit
import Foundation
import ZIPFoundation

/// Downloads a chapter's page images, packs them into a CBZ archive with a
/// ComicInfo.xml sidecar, and imports the result into the vault under a series
/// folder. This is the bridge between a live source browser and the existing
/// manga shelf/reader.
enum MangaSourceImport {
    struct Result: Sendable {
        let entry: VaultEntry
        let chapter: Double?
        let manifest: VaultManifest
    }

    enum ImportError: LocalizedError, Sendable {
        case missingChapter
        case noChapters
        case downloadFailed(String)
        case packFailed

        var errorDescription: String? {
            switch self {
            case .missingChapter:
                "That chapter has no downloadable pages."
            case .noChapters:
                "No downloadable chapters were found for this series."
            case .downloadFailed(let name):
                "Could not download \(name)."
            case .packFailed:
                "Could not package the chapter archive."
            }
        }
    }

    /// Resolves (or creates) the series folder under the Manga root and returns
    /// the folder ID plus the manga root folder ID for a fresh setup.
    static func seriesFolderID(
        for series: String,
        in manifest: inout VaultManifest,
        mangaRootID: UUID? = nil
    ) -> UUID {
        var folders = manifest.folders ?? []
        let root: VaultFolder
        if let mangaRootID,
           let existing = folders.first(where: { $0.id == mangaRootID }) {
            root = existing
        } else if let index = folders.firstIndex(where: {
            $0.parentID == nil && $0.name.caseInsensitiveCompare("Manga") == .orderedSame
        }) {
            root = folders[index]
        } else {
            root = VaultFolder(
                id: UUID(), name: "Manga", createdAt: Date(),
                iconName: "books.vertical.fill"
            )
            folders.insert(root, at: 0)
            manifest.folders = folders
        }

        let normalized = BookArchiveService.normalizedSeriesTitle(series)
        if let index = folders.firstIndex(where: {
            BookArchiveService.normalizedSeriesTitle($0.name)
                .caseInsensitiveCompare(normalized) == .orderedSame
        }) {
            return folders[index].id
        }
        let created = VaultFolder(
            id: UUID(), name: normalized, createdAt: Date(),
            iconName: "books.vertical.fill", parentID: root.id
        )
        folders.append(created)
        manifest.folders = folders
        return created.id
    }

    /// Downloads the chapter pages, packs them into a CBZ, and imports it.
    static func importChapter(
        item: MangaSourceItem,
        chapter: MangaSourceChapter,
        sourceName: String,
        folderURL: URL,
        key: SymmetricKey,
        currentManifest: VaultManifest,
        mangaRootID: UUID? = nil,
        persistManifest: Bool = true
    ) async throws -> Result {
        let pages: [URL]
        if chapter.pages.isEmpty && item.source == MangaDexSource.id {
            pages = try await MangaDexSourceClient.pageURLs(for: chapter.id)
        } else {
            pages = chapter.pages
        }
        guard !pages.isEmpty else { throw ImportError.missingChapter }

        var manifest = currentManifest
        let folderID = seriesFolderID(for: item.title, in: &manifest, mangaRootID: mangaRootID)

        let metadata = BookImportMetadata(
            series: item.title,
            title: chapter.title ?? (chapter.chapter.map { "Chapter \($0)" } ?? item.title),
            author: item.subtitle,
            summary: nil,
            volume: nil,
            chapter: chapter.chapter,
            pageCount: chapter.pageCount
        )

        let saved = try await Task.detached(priority: .userInitiated) {
            // Pages stream through the staging directory so a long chapter
            // never holds every image's bytes in memory at once.
            let stagingDirectory = FileManager.default.temporaryDirectory
                .appendingPathComponent("ContextManga", isDirectory: true)
                .appendingPathComponent(UUID().uuidString, isDirectory: true)
            defer { try? FileManager.default.removeItem(at: stagingDirectory) }
            let pageFiles = try await downloadPages(pages, into: stagingDirectory)
            let archiveURL = try packChapter(
                pages: pageFiles,
                in: stagingDirectory,
                series: item.title,
                chapter: chapter
            )
            return try VaultStore.importFile(
                at: archiveURL,
                folderURL: folderURL,
                key: key,
                currentManifest: manifest,
                destinationFolderID: folderID,
                bookMetadata: metadata,
                persistManifest: persistManifest,
                sourceApplication: sourceName
            )
        }.value

        let previousIDs = Set(currentManifest.entries.map(\.id))
        guard let created = saved.entries.first(where: { !previousIDs.contains($0.id) }) else {
            throw ImportError.packFailed
        }
        return Result(entry: created, chapter: chapter.chapter, manifest: saved)
    }

    /// Writes each page to disk as it arrives and returns the archive entry
    /// names plus their file URLs. Holding every page's bytes in memory made
    /// a long chapter cost roughly its unpacked size.
    private static func downloadPages(
        _ pages: [URL],
        into directory: URL,
        progress: (@Sendable (Int, Int) -> Void)? = nil
    ) async throws -> [(path: String, fileURL: URL)] {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var files: [(path: String, fileURL: URL)] = []
        files.reserveCapacity(pages.count)
        let count = pages.count
        for (index, url) in pages.enumerated() {
            let data = try await fetchPage(url)
            let ext = url.pathExtension.lowercased().isEmpty ? "jpg" : url.pathExtension.lowercased()
            let path = "page-\(String(format: "%04d", index + 1)).\(ext)"
            let fileURL = directory.appendingPathComponent(path)
            try data.write(to: fileURL, options: .atomic)
            files.append((path: path, fileURL: fileURL))
            progress?(index + 1, count)
        }
        return files
    }

    private static func fetchPage(_ url: URL) async throws -> Data {
        for attempt in 0..<3 {
            guard await MangaRateLimiter.shared.wait() else { throw CancellationError() }
            guard let (data, response) = try? await URLSession.shared.data(from: url),
                  let http = response as? HTTPURLResponse else {
                if attempt < 2 { await MangaRateLimiter.shared.backoff(retryAfter: nil); continue }
                throw ImportError.downloadFailed(url.lastPathComponent)
            }
            if http.statusCode == 429 {
                let retryAfter = MangaRateLimiter.retryDelay(for: http)
                await MangaRateLimiter.shared.backoff(retryAfter: retryAfter)
                if attempt < 2 {
                    continue
                }
                throw ImportError.downloadFailed(url.lastPathComponent)
            }
            guard (200..<300).contains(http.statusCode), data.count > 0 else {
                if attempt < 2 { await MangaRateLimiter.shared.backoff(retryAfter: nil); continue }
                throw ImportError.downloadFailed(url.lastPathComponent)
            }
            return data
        }
        throw ImportError.downloadFailed(url.lastPathComponent)
    }

    /// Streams each on-disk page into the archive. Page images are already
    /// compressed, so they are stored verbatim and only the XML sidecar —
    /// the one entry deflate can still shrink — keeps compression.
    private static func packChapter(
        pages: [(path: String, fileURL: URL)],
        in directory: URL,
        series: String,
        chapter: MangaSourceChapter
    ) throws -> URL {
        let archiveURL = directory.appendingPathComponent("chapter.cbz")
        let archive = try Archive(url: archiveURL, accessMode: .create)
        for page in pages {
            guard let byteCount = try? page.fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                  byteCount > 0 else { throw ImportError.packFailed }
            let handle = try FileHandle(forReadingFrom: page.fileURL)
            defer { try? handle.close() }
            try archive.addEntry(
                with: page.path,
                type: .file,
                uncompressedSize: Int64(byteCount),
                compressionMethod: .none
            ) { position, size in
                try handle.seek(toOffset: UInt64(position))
                return try handle.read(upToCount: size) ?? Data()
            }
        }
        let comicInfo = comicInfoXML(series: series, chapter: chapter)
        try archive.addEntry(
            with: "ComicInfo.xml",
            type: .file,
            uncompressedSize: Int64(comicInfo.count),
            compressionMethod: .deflate
        ) { position, size in
            let start = Int(position)
            let end = min(start + size, comicInfo.count)
            return comicInfo.subdata(in: start..<end)
        }
        return archiveURL
    }

    private static func comicInfoXML(series: String, chapter: MangaSourceChapter) -> Data {
        let number = chapter.chapter.map {
            $0.rounded() == $0 ? String(Int($0)) : String($0)
        } ?? ""
        let title = chapter.title ?? ""
        let escapedSeries = xmlEscaped(series)
        let escapedTitle = xmlEscaped(title)
        let xml = """
        <?xml version="1.0" encoding="UTF-8"?>
        <ComicInfo>
          <Series>\(escapedSeries)</Series>
          <Title>\(escapedTitle)</Title>
          <Number>\(number)</Number>
        </ComicInfo>
        """
        return Data(xml.utf8)
    }

    private static func xmlEscaped(_ value: String) -> String {
        value
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }
}
