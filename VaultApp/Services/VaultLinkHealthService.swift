import Foundation

/// Periodic reachability checks for saved links.
///
/// Social posts are archived in full, but ordinary saved links keep only a URL
/// and a cached title. Over time a library quietly fills with dead references
/// and nothing surfaces that until the user taps one. This performs a cheap,
/// bounded liveness check and records the result on the entry so the UI can
/// flag links that no longer resolve.
enum VaultLinkHealthService {
    /// Links are re-checked at most this often.
    static let recheckInterval: TimeInterval = 14 * 24 * 60 * 60
    /// Upper bound per activation so this never becomes a crawl.
    static let batchLimit = 12
    /// Batch checks run concurrently with a small cap: one slow host must not
    /// serialize a 20-second timeout onto every link behind it.
    static let checkConcurrency = 3

    struct Result: Sendable {
        let entryID: UUID
        let statusCode: Int?
        let isUnreachable: Bool
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    /// Entries due for a check, oldest first.
    static func candidates(in entries: [VaultEntry], now: Date = Date()) -> [VaultEntry] {
        entries
            .filter { entry in
                guard entry.kind == .link, entry.deletedAt == nil, !entry.ephemeralDuplicate else { return false }
                guard entry.sourceURL != nil || URL(string: entry.originalName) != nil else { return false }
                guard let checked = entry.linkLastCheckedAt else { return true }
                return now.timeIntervalSince(checked) >= recheckInterval
            }
            .sorted {
                ($0.linkLastCheckedAt ?? .distantPast) < ($1.linkLastCheckedAt ?? .distantPast)
            }
    }

    static func url(for entry: VaultEntry) -> URL? {
        if let source = entry.sourceURL, let url = URL(string: source) { return url }
        return URL(string: entry.originalName)
    }

    static func check(_ entry: VaultEntry) async -> Result? {
        guard let url = url(for: entry), let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "HEAD"
        request.setValue(
            "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15",
            forHTTPHeaderField: "User-Agent"
        )

        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            // A transport failure is not conclusive: many hosts reject HEAD or
            // block automated agents. Record it without marking the link dead.
            return Result(entryID: entry.id, statusCode: nil, isUnreachable: false)
        }

        // Only treat a definitive "gone" as unreachable. Rate limiting,
        // challenges, and auth walls all mean the link is still real.
        let unreachable = http.statusCode == 404 || http.statusCode == 410
        return Result(entryID: entry.id, statusCode: http.statusCode, isUnreachable: unreachable)
    }
}
