import CryptoKit
import Foundation

struct MangaImportResult {
    let manifest: VaultManifest
    let imported: Int
    let duplicates: Int
    let failures: [String]
}

enum MangaImportPipeline {
    static func importArchives(
        _ archives: [URL],
        sourceFolderName: String,
        folderURL: URL,
        key: SymmetricKey,
        startingManifest: VaultManifest,
        persistManifest: Bool = true
    ) -> MangaImportResult {
        let baselineEntryIDs = Set(startingManifest.entries.map(\.id))
        var working = startingManifest
        var folders = working.folders ?? []
        let mangaRoot: VaultFolder
        if let index = folders.firstIndex(where: { folder in
            folder.parentID == nil && folder.name.caseInsensitiveCompare("Manga") == .orderedSame
        }) {
            mangaRoot = folders[index]
        } else {
            mangaRoot = VaultFolder(
                id: UUID(), name: "Manga", createdAt: Date(), iconName: "books.vertical.fill"
            )
            folders.insert(mangaRoot, at: 0)
            working.folders = folders
        }

        var imported = 0
        var duplicates = 0
        var failures: [String] = []
        for (index, archiveURL) in archives.enumerated() {
            do {
                let inspection = try BookArchiveService.inspectComic(at: archiveURL)
                let parsedSeries = inspection.metadata.series.map(BookArchiveService.normalizedSeriesTitle)
                let series = parsedSeries?.isEmpty == false ? parsedSeries! : sourceFolderName
                folders = working.folders ?? folders
                let seriesID: UUID
                if let existingIndex = folders.firstIndex(where: { folder in
                    BookArchiveService.normalizedSeriesTitle(folder.name)
                        .caseInsensitiveCompare(series) == .orderedSame
                }) {
                    folders[existingIndex].name = series
                    folders[existingIndex].parentID = mangaRoot.id
                    seriesID = folders[existingIndex].id
                } else {
                    let created = VaultFolder(
                        id: UUID(), name: series, createdAt: Date(),
                        iconName: "books.vertical.fill", parentID: mangaRoot.id
                    )
                    folders.append(created)
                    seriesID = created.id
                }
                working.folders = folders
                let oldIDs = Set(working.entries.map(\.id))
                working = try VaultStore.importFile(
                    at: archiveURL,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: working,
                    destinationFolderID: seriesID,
                    bookMetadata: inspection.metadata,
                    persistManifest: false
                )
                if let newIndex = working.entries.firstIndex(where: { !oldIDs.contains($0.id) }) {
                    let number = inspection.metadata.chapter ?? inspection.metadata.volume ?? Double(index + 1)
                    let formatted = number.rounded() == number ? String(Int(number)) : String(number)
                    working.entries[newIndex].originalName = inspection.metadata.chapter != nil
                        ? "Chapter \(formatted)" : "Volume \(formatted)"
                    working.entries[newIndex].bookSeries = series
                    if working.entries[newIndex].ephemeralDuplicate { duplicates += 1 }
                    else { imported += 1 }
                }
            } catch {
                VaultPrivacyLog.failure("manga archive import failed: \(VaultPrivacyLog.fileToken(archiveURL.lastPathComponent))", error: error, category: "manga-import")
                failures.append(archiveURL.lastPathComponent)
            }
        }
        do {
            if persistManifest { working = try VaultStore.saveManifest(working, folderURL: folderURL, key: key) }
        } catch {
            VaultPrivacyLog.failure("manga manifest save failed", error: error, category: "manga-import")
            let uncommitted = working.entries.filter { !baselineEntryIDs.contains($0.id) }
            VaultStore.discardUncommittedEntries(uncommitted, folderURL: folderURL)
            failures.append("Encrypted library index")
            working = startingManifest
            imported = 0
            duplicates = 0
        }
        return MangaImportResult(
            manifest: working,
            imported: imported,
            duplicates: duplicates,
            failures: failures
        )
    }
}
