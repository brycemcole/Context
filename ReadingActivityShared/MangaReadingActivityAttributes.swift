import ActivityKit
import Foundation

struct MangaReadingActivityAttributes: ActivityAttributes {
    struct ContentState: Codable, Hashable {
        var entryID: UUID
        var chapterTitle: String
        var page: Int
        var pageCount: Int
        var previewName: String?
    }

    var seriesTitle: String
}

enum MangaReadingPreviewStore {
    static let appGroupIdentifier = "group.com.bryce.vault"

    static var directory: URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroupIdentifier)?
            .appendingPathComponent("ReadingActivity", isDirectory: true)
    }

    static func url(named name: String) -> URL? {
        directory?.appendingPathComponent(name, isDirectory: false)
    }
}

struct MangaReadingResume: Equatable, Sendable {
    let entryID: UUID
    let page: Int

    static let scheme = "contextvault"
    private static let host = "manga"

    var url: URL {
        var components = URLComponents()
        components.scheme = Self.scheme
        components.host = Self.host
        components.queryItems = [
            URLQueryItem(name: "entry", value: entryID.uuidString),
            URLQueryItem(name: "page", value: String(page)),
        ]
        return components.url!
    }

    init(entryID: UUID, page: Int) {
        self.entryID = entryID
        self.page = page
    }

    init?(url: URL) {
        guard url.scheme == Self.scheme, url.host == Self.host,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let id = items.first(where: { $0.name == "entry" })?.value.flatMap(UUID.init(uuidString:)),
              let page = items.first(where: { $0.name == "page" })?.value.flatMap(Int.init)
        else { return nil }
        self.init(entryID: id, page: max(0, page))
    }
}
