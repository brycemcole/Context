import Foundation

/// Finds missing chapter numbers inside manga series folders.
///
/// Series order everywhere else in the app sorts on `bookChapter` falling back
/// to `bookVolume`, so the gap detector uses the same key — what it calls a
/// gap is exactly what the shelf would show as an interruption. Downloaded
/// chapters and CBZ imports both carry these numbers via ComicInfo.xml or
/// filename parsing, so this works on both import paths without new metadata.
enum MangaGapDetector {
    struct SeriesReport: Identifiable, Equatable, Sendable {
        struct MissingRange: Equatable, Sendable {
            let start: Int
            let end: Int

            var count: Int { end - start + 1 }
            var label: String { start == end ? "#\(start)" : "#\(start)–#\(end)" }
        }

        let folder: VaultFolder
        let presentNumbers: [Int]
        let missing: [MissingRange]

        var id: UUID { folder.id }
        var missingCount: Int { missing.reduce(0) { $0 + $1.count } }

        var summary: String? {
            guard !missing.isEmpty else { return nil }
            let unit = missingCount == 1 ? "chapter" : "chapters"
            let ranges = missing.map(\.label).joined(separator: ", ")
            return "Missing \(missingCount) \(unit): \(ranges)"
        }
    }

    /// One report per series, only series that actually have gaps.
    static func reports(folders: [VaultFolder], entries: [VaultEntry]) -> [SeriesReport] {
        folders.compactMap { report(folder: $0, entries: entries) }
            .filter { !$0.missing.isEmpty }
            .sorted { $0.folder.name.localizedStandardCompare($1.folder.name) == .orderedAscending }
    }

    static func report(folder: VaultFolder, entries: [VaultEntry]) -> SeriesReport {
        let numbers = entries
            .filter {
                $0.kind == .comic
                    && $0.folderID == folder.id
                    && $0.deletedAt == nil
                    && !$0.ephemeralDuplicate
            }
            .compactMap { ($0.bookChapter ?? $0.bookVolume).flatMap(chapterSlot) }
        let present = Set(numbers)
        return SeriesReport(folder: folder, presentNumbers: present.sorted(), missing: gaps(in: present))
    }

    /// Interludes like chapter "25.5" fill slot 25 — readers count them as
    /// part of the surrounding range, and a 25/26 library with a 25.5 should
    /// not report 25 missing.
    static func chapterSlot(_ value: Double) -> Int? {
        guard value > 0, value.isFinite, value <= 100_000 else { return nil }
        return Int(value.rounded(.down))
    }

    static func gaps(in present: Set<Int>) -> [SeriesReport.MissingRange] {
        guard let highest = present.max(), highest >= 1 else { return [] }
        var missing: [SeriesReport.MissingRange] = []
        var runStart: Int?
        for slot in 1...highest {
            if present.contains(slot) {
                if let start = runStart {
                    missing.append(.init(start: start, end: slot - 1))
                    runStart = nil
                }
            } else if runStart == nil {
                runStart = slot
            }
        }
        if let start = runStart {
            missing.append(.init(start: start, end: highest))
        }
        return missing
    }
}
