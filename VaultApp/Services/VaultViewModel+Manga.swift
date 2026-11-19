import CryptoKit
import AVFoundation
import BackgroundTasks
import Foundation
import LinkPresentation
import OSLog
import os
import QuickLookThumbnailing
import UIKit
import UniformTypeIdentifiers
import ZIPFoundation

/// Manga and comics: series import (local folders and source chapters), the
/// comic page reader cache, reading state, and the manga library migration.
@MainActor
extension VaultViewModel {
    /// Items the user started but has not finished, most recent first.
    ///
    /// Reading position, elapsed time, and completion were already persisted;
    /// nothing surfaced them, so resuming meant navigating back by memory.
    func continueReadingEntries(limit: Int = 12) -> [VaultEntry] {
        manifest.entries
            .filter { entry in
                guard entry.deletedAt == nil, !entry.ephemeralDuplicate else { return false }
                guard entry.lastReadAt != nil, entry.completedAt == nil else { return false }
                // Only content with a meaningful resume position qualifies.
                let hasPosition = (entry.lastPageIndex ?? 0) > 0 || (entry.lastChapterIndex ?? 0) > 0
                guard hasPosition else { return false }
                return entryCanAppearInAggregate(entry)
            }
            .sorted { ($0.lastReadAt ?? .distantPast) > ($1.lastReadAt ?? .distantPast) }
            .prefix(limit)
            .map { $0 }
    }

    /// Fractional progress through an item, when its length is known.
    func readingProgress(for entry: VaultEntry) -> Double? {
        guard let pageCount = entry.pageCount, pageCount > 1,
              let lastPage = entry.lastPageIndex else { return nil }
        return min(1, max(0, Double(lastPage) / Double(pageCount - 1)))
    }

    func importMangaFolder(_ directory: URL) async {
        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard let folderURL, let key else { return }
        let didAccess = directory.startAccessingSecurityScopedResource()
        defer { if didAccess { directory.stopAccessingSecurityScopedResource() } }
        let archives: [URL] = await Task.detached(priority: .utility) { () -> [URL] in
            let keys: [URLResourceKey] = [.isRegularFileKey]
            guard let enumerator = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: keys) else { return [] }
            return enumerator.compactMap { $0 as? URL }
                .filter { $0.pathExtension.lowercased() == "cbz" }
                .sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
        }.value
        guard !archives.isEmpty else {
            recordImportFailure("No CBZ files were found in that folder.", label: "Manga import failed")
            return
        }

        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        let startingManifest = manifest
        let sessionID = vaultSessionID
        transferProgress = 0.05
        syncStatus = "Importing \(archives.count) manga files in background"
        let sourceFolderName = directory.lastPathComponent
        let result = await Task.detached(priority: .userInitiated) {
            MangaImportPipeline.importArchives(
                archives,
                sourceFolderName: sourceFolderName,
                folderURL: folderURL,
                key: key,
                startingManifest: startingManifest,
                persistManifest: false
            )
        }.value
        do {
            _ = try await commitPreparedImport(result.manifest, baseline: startingManifest, folderURL: folderURL, key: key, sessionID: sessionID)
        } catch {
            recordImportFailure(error, label: "Manga import failed")
            transferProgress = nil
            return
        }
        let imported = result.imported
        let duplicates = result.duplicates
        let failures = result.failures
        transferProgress = nil
        statusMessage = duplicates == 0
            ? "Imported \(imported) manga chapter\(imported == 1 ? "" : "s") into series folders."
            : "Imported \(imported) missing chapter\(imported == 1 ? "" : "s"); \(duplicates) duplicate\(duplicates == 1 ? "" : "s") staged temporarily."
        if !failures.isEmpty {
            recordImportFailure("Could not import: \(failures.prefix(3).joined(separator: ", "))", label: "Manga import failed")
        }
        syncStatus = localSaveStatus("Manga saved")
    }

    /// Downloads a browsed source chapter, packs it into a CBZ, and imports it
    /// into the vault's manga shelf. Returns the created entry so the UI can
    /// open the reader.
    @discardableResult
    func importSourceChapter(
        _ chapter: MangaSourceChapter,
        item: MangaSourceItem,
        source: MangaSource
    ) async -> VaultEntry? {
        await importGate.acquire()
        defer { Task { await importGate.release() } }
        guard let folderURL, let key else { return nil }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        let baseline = manifest
        let sessionID = vaultSessionID
        do {
            let result = try await MangaSourceImport.importChapter(
                item: item,
                chapter: chapter,
                sourceName: source.name,
                folderURL: folderURL,
                key: key,
                currentManifest: baseline,
                mangaRootID: nil,
                persistManifest: false
            )
            _ = try await commitPreparedImport(result.manifest, baseline: baseline, folderURL: folderURL, key: key, sessionID: sessionID)
            statusMessage = "Imported \(result.entry.bookTitle ?? result.entry.originalName)"
            return result.entry
        } catch {
            recordImportFailure(error, label: "Manga import failed")
            return nil
        }
    }

    /// Adds a manga series to the library as an immediate, queued promise.
    /// The series folder is created right away and a background task is
    /// started that downloads chapters one at a time (paced to respect the
    /// source's rate limits), importing each into the folder as it lands.
    @discardableResult
    func queueMangaImport(
        item: MangaSourceItem,
        source: MangaSource
    ) async -> UUID? {
        guard folderURL != nil, key != nil else { return nil }
        guard let adapter = MangaSourceRegistry.adapter(for: source) else {
            recordImportFailure("This source has no live adapter yet.", label: "Manga import failed")
            return nil
        }
        let folderID = registerMangaSeriesFolder(for: item.title)
        guard folderID != nil else {
            recordImportFailure("Could not create the manga series folder.", label: "Manga import failed")
            return nil
        }

        let operationID = entryTransferState.log(
            "Adding \(item.title)",
            detail: "Queued",
            progress: 0,
            currentItemName: item.title,
            systemImage: "arrow.down.circle"
        )
        statusMessage = "Added \(item.title) to your library — downloading chapters…"

        Task { [weak self] in
            guard let self else { return }
            do {
                let chapters = try await adapter.chapters(for: item)
                guard !chapters.isEmpty else {
                    await MainActor.run {
                        self.entryTransferState.fail(operationID, error: MangaSourceImport.ImportError.noChapters)
                        self.statusMessage = "No downloadable chapters for \(item.title)."
                    }
                    return
                }
                let ordered = chapters.sorted { lhs, rhs in
                    let l = lhs.chapter ?? .greatestFiniteMagnitude
                    let r = rhs.chapter ?? .greatestFiniteMagnitude
                    return l == r
                        ? (lhs.publishedAt ?? .distantPast) < (rhs.publishedAt ?? .distantPast)
                        : l < r
                }
                var imported = 0
                var failed = 0
                let total = ordered.count
                for chapter in ordered {
                    try Task.checkCancellation()
                    if await self.importSourceChapter(chapter, item: item, source: source) != nil {
                        imported += 1
                        self.entryTransferState.update(
                            operationID,
                            detail: "Imported \(imported) of \(total) chapters",
                            progress: Double(imported) / Double(total),
                            currentItemName: chapter.chapter.map { "Chapter \($0)" } ?? item.title
                        )
                    } else {
                        failed += 1
                    }
                }
                await MainActor.run {
                    if imported == 0 && failed > 0 {
                        self.entryTransferState.fail(operationID, error: MangaSourceImport.ImportError.downloadFailed(item.title))
                        self.statusMessage = "Could not download any chapters for \(item.title)."
                    } else {
                        self.entryTransferState.complete(operationID, detail: "Imported \(imported) chapter\(imported == 1 ? "" : "s") — \(failed) skipped")
                        self.statusMessage = "Added \(item.title) to your library."
                    }
                }
            } catch {
                await MainActor.run {
                    self.entryTransferState.fail(operationID, error: error)
                }
            }
        }
        return folderID
    }

    private func registerMangaSeriesFolder(for title: String) -> UUID? {
        let normalized = BookArchiveService.normalizedSeriesTitle(title)
        if let existing = currentFolders.first(where: {
            $0.parentID != nil && BookArchiveService.normalizedSeriesTitle($0.name).caseInsensitiveCompare(normalized) == .orderedSame
        }) {
            return existing.id
        }
        let mangaID = currentFolders.first(where: {
            $0.parentID == nil && $0.name.caseInsensitiveCompare("Manga") == .orderedSame
        })?.id
        createFolder(named: normalized, iconName: "books.vertical.fill", parentID: mangaID)
        return currentFolders.first(where: {
            $0.parentID == mangaID && BookArchiveService.normalizedSeriesTitle($0.name).caseInsensitiveCompare(normalized) == .orderedSame
        })?.id
    }

    func updateMangaMetadata(folder: VaultFolder, name rawName: String, coverData: Data?, contentType: UTType?) async {
        guard let folderURL, let key else { return }
        let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return }
        isBusy = true
        defer { isBusy = false }
        do {
            var updated = manifest
            let previousCoverID = folder.coverEntryID
            if let coverData {
                let oldIDs = Set(updated.entries.map(\.id))
                let importSnapshot = updated
                let imported = try await Task.detached(priority: .userInitiated) {
                    try VaultStore.importPayloads(
                        [ImportPayload(data: coverData, originalName: "\(name) Cover.\((contentType ?? .jpeg).preferredFilenameExtension ?? "jpg")", contentType: contentType ?? .jpeg, kind: .photo)],
                        folderURL: folderURL,
                        key: key,
                        currentManifest: importSnapshot,
                        destinationFolderID: folder.id
                    )
                }.value
                updated = imported
                if let newCover = updated.entries.first(where: { !oldIDs.contains($0.id) }),
                   let index = updated.folders?.firstIndex(where: { $0.id == folder.id }) {
                    updated.folders?[index].coverEntryID = newCover.id
                }
            }
            if let index = updated.folders?.firstIndex(where: { $0.id == folder.id }) {
                updated.folders?[index].name = name
            }
            if let previousCoverID,
               previousCoverID != updated.folders?.first(where: { $0.id == folder.id })?.coverEntryID,
               let oldCover = updated.entries.first(where: { $0.id == previousCoverID }) {
                updated = try VaultStore.permanentlyDelete(ids: [oldCover.id], folderURL: folderURL, key: key, currentManifest: updated)
            }
            updated.updatedAt = Date()
            manifest = try VaultStore.saveManifest(updated, folderURL: folderURL, key: key)
            thumbnailCache.removeValue(forKey: previousCoverID ?? UUID())
            statusMessage = "Manga metadata updated."
        } catch { errorMessage = error.localizedDescription }
    }

    func saveReadingState(entryID: UUID, page: Int? = nil, chapter: Int? = nil, pageCount: Int? = nil, highlights: [ReaderHighlight]? = nil) async {
        guard folderURL != nil, key != nil,
              let index = manifest.entries.firstIndex(where: { $0.id == entryID }) else { return }
        var updated = manifest
        if let page { updated.entries[index].lastPageIndex = page }
        if let chapter { updated.entries[index].lastChapterIndex = chapter }
        if let pageCount { updated.entries[index].pageCount = pageCount }
        if page != nil {
            updated.entries[index].lastReadAt = Date()
            if let page, let total = updated.entries[index].pageCount, page + 1 >= total {
                updated.entries[index].completedAt = updated.entries[index].completedAt ?? Date()
            }
        }
        if let highlights { updated.entries[index].readerHighlights = highlights }
        updated.updatedAt = Date()
        manifest = updated
        scheduleDeferredManifestPersistence()
    }

    func togglePageBookmark(entryID: UUID, page: Int) async -> Bool {
        guard let folderURL, let key,
              let index = manifest.entries.firstIndex(where: { $0.id == entryID }) else { return false }
        var updated = manifest
        var pages = Set(updated.entries[index].bookmarkedPages ?? [])
        let added: Bool
        if pages.contains(page) { pages.remove(page); added = false }
        else { pages.insert(page); added = true }
        updated.entries[index].bookmarkedPages = pages.sorted()
        updated.updatedAt = Date()
        if let saved = try? await Task.detached(priority: .utility, operation: {
            try VaultStore.saveManifest(updated, folderURL: folderURL, key: key)
        }).value { manifest = saved }
        return added
    }

    func toggleReportedPage(entryID: UUID, page: Int) async -> Bool {
        guard let folderURL, let key,
              let index = manifest.entries.firstIndex(where: { $0.id == entryID }) else { return false }
        var updated = manifest
        var pages = Set(updated.entries[index].reportedPages ?? [])
        let reported: Bool
        if pages.contains(page) { pages.remove(page); reported = false }
        else { pages.insert(page); reported = true }
        updated.entries[index].reportedPages = pages.sorted()
        updated.updatedAt = Date()
        if let saved = try? await Task.detached(priority: .utility, operation: {
            try VaultStore.saveManifest(updated, folderURL: folderURL, key: key)
        }).value { manifest = saved }
        return reported
    }

    func addReadingDuration(entryID: UUID, seconds: Double) async {
        guard seconds >= 1, folderURL != nil, key != nil,
              let index = manifest.entries.firstIndex(where: { $0.id == entryID }) else { return }
        var updated = manifest
        updated.entries[index].readingSeconds = (updated.entries[index].readingSeconds ?? 0) + seconds
        updated.entries[index].lastReadAt = Date()
        updated.updatedAt = Date()
        manifest = updated
        scheduleDeferredManifestPersistence()
    }

    func setComicReadState(entryIDs: Set<UUID>, read: Bool) async {
        guard !entryIDs.isEmpty, let folderURL, let key else { return }
        var updated = manifest
        let now = Date()
        for index in updated.entries.indices where entryIDs.contains(updated.entries[index].id) && updated.entries[index].kind == .comic {
            if read {
                updated.entries[index].lastPageIndex = max(0, (updated.entries[index].pageCount ?? 1) - 1)
                updated.entries[index].lastReadAt = now
                updated.entries[index].completedAt = now
            } else {
                updated.entries[index].lastPageIndex = nil
                updated.entries[index].lastReadAt = nil
                updated.entries[index].completedAt = nil
            }
        }
        updated.updatedAt = now
        do {
            manifest = try await Task.detached(priority: .utility) {
                try VaultStore.saveManifest(updated, folderURL: folderURL, key: key)
            }.value
        } catch { errorMessage = error.localizedDescription }
    }

    func comicPageURL(
        for entry: VaultEntry,
        pageIndex: Int,
        priority: VaultThumbnailLoadPriority = .visible
    ) async -> URL? {
        let cacheKey = "\(entry.id.uuidString)-\(pageIndex)"
        if let cached = comicPageCache.value(for: cacheKey), FileManager.default.fileExists(atPath: cached.path) { return cached }
        if let request = comicPageRequestTasks[cacheKey] { return await request.value }
        guard let archive = await previewURL(for: entry) else { return nil }
        let paths: [String]
        if let cachedPaths = comicPagePathsCache.value(for: entry.id) {
            paths = cachedPaths
        } else {
            let request: Task<[String], Error>
            if let active = comicPagePathsRequestTasks[entry.id] {
                request = active
            } else {
                request = Task.detached(priority: .utility) {
                    try BookArchiveService.comicPagePaths(at: archive)
                }
                comicPagePathsRequestTasks[entry.id] = request
            }
            guard let inspected = try? await request.value else {
                comicPagePathsRequestTasks[entry.id] = nil
                return nil
            }
            comicPagePathsRequestTasks[entry.id] = nil
            paths = inspected
            _ = comicPagePathsCache.insert(inspected, for: entry.id)
        }
        guard paths.indices.contains(pageIndex) else { return nil }

        // ZIP extraction is storage-heavy and synchronous. Serialize it so a
        // canceled run of look-ahead pages cannot pile up behind fast scrolling.
        // The priority-aware gate lets the newly visible page pass queued prefetch.
        guard await comicPageWorkGate.acquire(priority: priority) else { return nil }
        if let cached = comicPageCache.value(for: cacheKey), FileManager.default.fileExists(atPath: cached.path) {
            await comicPageWorkGate.release()
            return cached
        }
        if let request = comicPageRequestTasks[cacheKey] {
            await comicPageWorkGate.release()
            return await request.value
        }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ContextComicPages", isDirectory: true)
        let sourceExtension = URL(fileURLWithPath: paths[pageIndex]).pathExtension.lowercased()
        let fileExtension = sourceExtension.isEmpty ? "img" : sourceExtension
        let url = directory.appendingPathComponent("\(cacheKey).\(fileExtension)")
        let pagePath = paths[pageIndex]
        let request = Task.detached(priority: priority.taskPriority) { () -> URL? in
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                try BookArchiveService.extractComicPage(at: pagePath, from: archive, to: url)
                try? FileManager.default.setAttributes(
                    [.protectionKey: FileProtectionType.complete],
                    ofItemAtPath: url.path
                )
                return url
            } catch {
                try? FileManager.default.removeItem(at: url)
                return nil
            }
        }
        comicPageRequestTasks[cacheKey] = request
        let extracted = await request.value
        comicPageRequestTasks[cacheKey] = nil
        await comicPageWorkGate.release()
        if let extracted {
            let evicted = comicPageCache.insertEvicting(extracted, for: cacheKey).filter { $0 != extracted }
            removeComicPageFiles(evicted)
        }
        return extracted
    }

    func cachedComicPageURL(for entry: VaultEntry, pageIndex: Int) -> URL? {
        guard let cached = comicPageCache.value(for: "\(entry.id.uuidString)-\(pageIndex)"),
              FileManager.default.fileExists(atPath: cached.path) else { return nil }
        return cached
    }

    func trimComicPages(for entry: VaultEntry, before page: Int) {
        guard page > 0 else { return }
        let prefix = "\(entry.id.uuidString)-"
        let stale = comicPageCache.storage.filter { key, _ in
            guard key.hasPrefix(prefix), let index = Int(key.dropFirst(prefix.count)) else { return false }
            return index < page
        }
        guard !stale.isEmpty else { return }
        for key in stale.keys { comicPageCache.removeValue(forKey: key) }
        removeComicPageFiles(Array(stale.values))
    }

    private func removeComicPageFiles(_ urls: [URL]) {
        guard !urls.isEmpty else { return }
        Task.detached(priority: .background) {
            for url in urls { try? FileManager.default.removeItem(at: url) }
        }
    }

    @discardableResult
    func prefetchComicPages(
        for entry: VaultEntry,
        around page: Int,
        maxPixelSize: Int = 3_072,
        ahead: Int = 6,
        behind: Int = 1
    ) async -> Int {
        let total = entry.pageCount ?? 0
        var readyCount = 0
        let indexes = MangaReaderLogic.prefetchPageIndexes(around: page, pageCount: total, ahead: ahead, behind: behind)
        for index in indexes {
            guard !Task.isCancelled else { return readyCount }
            guard let url = await comicPageURL(for: entry, pageIndex: index, priority: .background) else { continue }
            if await VaultImageLoader.mangaPageImage(
                at: url,
                maxPixelSize: maxPixelSize,
                priority: .utility
            ) != nil {
                readyCount += 1
            }
        }
        return readyCount
    }

    func prefetchComicPageFiles(for entry: VaultEntry, around page: Int, ahead: Int = 40) async {
        let indexes = MangaReaderLogic.extractedPrefetchPageIndexes(
            around: page,
            pageCount: entry.pageCount ?? 0,
            ahead: ahead
        )
        for index in indexes {
            guard !Task.isCancelled else { return }
            _ = await comicPageURL(for: entry, pageIndex: index, priority: .background)
        }
    }

    func refreshComicMetadata(for entry: VaultEntry, archiveURL: URL) async -> VaultEntry {
        guard let folderURL, let key,
              let inspection = try? await Task.detached(priority: .utility, operation: { try BookArchiveService.inspectComic(at: archiveURL) }).value,
              let index = manifest.entries.firstIndex(where: { $0.id == entry.id }) else { return entry }
        var updated = manifest
        updated.entries[index].bookSeries = inspection.metadata.series ?? entry.bookSeries
        updated.entries[index].bookTitle = inspection.metadata.title
        updated.entries[index].bookAuthor = inspection.metadata.author
        updated.entries[index].bookSummary = inspection.metadata.summary
        updated.entries[index].bookVolume = inspection.metadata.volume ?? entry.bookVolume
        updated.entries[index].bookChapter = inspection.metadata.chapter ?? entry.bookChapter
        updated.entries[index].pageCount = inspection.pagePaths.count
        updated.updatedAt = Date()
        if let saved = try? await Task.detached(priority: .utility, operation: {
            try VaultStore.saveManifest(updated, folderURL: folderURL, key: key)
        }).value {
            manifest = saved
            return saved.entries.first(where: { $0.id == entry.id }) ?? entry
        }
        return entry
    }

    func migrateMangaLibraryIfNeeded() {
        guard let vaultID = config?.vaultId, folderURL != nil, key != nil else { return }
        let migrationKey = "storage.mangaLibraryMigration.v2.\(vaultID.uuidString)"
        guard !UserDefaults.standard.bool(forKey: migrationKey) else { return }
        defer { UserDefaults.standard.set(true, forKey: migrationKey) }
        let comics = manifest.entries.filter {
            $0.kind == .comic && $0.deletedAt == nil && !$0.ephemeralDuplicate && !entryIsInHiddenFolder($0)
        }
        guard !comics.isEmpty else { return }
        var folders = manifest.folders ?? []
        let mangaID: UUID
        var changed = false
        if let existing = folders.first(where: { $0.parentID == nil && $0.name.caseInsensitiveCompare("Manga") == .orderedSame }) {
            mangaID = existing.id
        } else {
            let manga = VaultFolder(id: UUID(), name: "Manga", createdAt: Date(), iconName: "books.vertical.fill")
            folders.insert(manga, at: 0)
            mangaID = manga.id
            changed = true
        }
        let comicsByFolder = Dictionary(grouping: comics.compactMap { entry in
            entry.folderID.map { ($0, entry) }
        }, by: { $0.0 }).mapValues { $0.map(\.1) }
        let folderIndices = Dictionary(uniqueKeysWithValues: folders.indices.map { (folders[$0].id, $0) })
        let entryIndices = Dictionary(uniqueKeysWithValues: manifest.entries.indices.map { (manifest.entries[$0].id, $0) })
        for (folderID, entries) in comicsByFolder {
            guard let folderIndex = folderIndices[folderID] else { continue }
            let series = BookArchiveService.normalizedSeriesTitle(entries.compactMap(\.bookSeries).first ?? folders[folderIndex].name)
            if folders[folderIndex].name != series || folders[folderIndex].parentID != mangaID {
                folders[folderIndex].name = series
                folders[folderIndex].parentID = mangaID
                changed = true
            }
            let ordered = entries.sorted { ($0.bookChapter ?? $0.bookVolume ?? .greatestFiniteMagnitude) < ($1.bookChapter ?? $1.bookVolume ?? .greatestFiniteMagnitude) }
            for (position, entry) in ordered.enumerated() {
                guard let index = entryIndices[entry.id] else { continue }
                let number = entry.bookChapter ?? entry.bookVolume ?? Double(position + 1)
                let formatted = number.rounded() == number ? String(Int(number)) : String(number)
                let title = entry.bookChapter != nil ? "Chapter \(formatted)" : "Volume \(formatted)"
                if manifest.entries[index].originalName != title || manifest.entries[index].bookSeries != series {
                    manifest.entries[index].originalName = title
                    manifest.entries[index].bookSeries = series
                    changed = true
                }
            }
        }
        guard changed else { return }
        manifest.folders = folders
        manifest.updatedAt = Date()
        persistCurrentManifestInBackground()
    }
}
