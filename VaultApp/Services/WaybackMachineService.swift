import Foundation

/// Minimal client for the Internet Archive's Wayback Machine.
///
/// Two operations power the dead-link autopsy: asking whether an archived
/// copy already exists (`/wayback/available`), and asking the Wayback Machine
/// to capture a fresh copy (`/save`). Both are plain, unauthenticated HTTP —
/// no account, no SDK, consistent with the rest of the app's network use.
enum WaybackMachineService {
    struct Snapshot: Equatable, Sendable {
        let url: URL
        let capturedAt: Date
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 60
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration)
    }()

    private static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15"

    /// The most recent successful capture of `url`, if one exists.
    static func closestSnapshot(for url: URL) async -> Snapshot? {
        guard var components = URLComponents(string: "https://archive.org/wayback/available") else { return nil }
        components.queryItems = [URLQueryItem(name: "url", value: url.absoluteString)]
        guard let requestURL = components.url else { return nil }
        var request = URLRequest(url: requestURL)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse, http.statusCode == 200 else { return nil }
        return parseAvailability(data, requestedURL: url)
    }

    /// Asks the Wayback Machine to capture `url` now. Returns whether the
    /// request was accepted; captures are queued server-side, so this only
    /// proves the request landed, not that the crawl finished.
    static func requestSnapshot(of url: URL) async -> Bool {
        guard var components = URLComponents(string: "https://web.archive.org/save") else { return false }
        // The save endpoint takes the target URL as raw path text; only the
        // path/query of the target needs escaping, its scheme separators don't.
        let encodedPath = "/" + url.absoluteString.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed.union(CharacterSet(charactersIn: ":")))!
        components.percentEncodedPath = encodedPath
        guard let requestURL = components.url else { return false }
        var request = URLRequest(url: requestURL)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (_, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return false }
        return (200..<400).contains(http.statusCode)
    }

    struct AvailabilityResponse: Decodable, Equatable, Sendable {
        struct Snapshots: Decodable, Equatable, Sendable {
            let closest: Closest?
        }
        struct Closest: Decodable, Equatable, Sendable {
            let url: String
            let timestamp: String
            let status: String?
        }
        let archived_snapshots: Snapshots
    }

    /// Extracted for tests: the availability endpoint's shape is the only
    /// contract this service depends on.
    static func parseAvailability(_ data: Data, requestedURL: URL) -> Snapshot? {
        guard let decoded = try? JSONDecoder().decode(AvailabilityResponse.self, from: data),
              let closest = decoded.archived_snapshots.closest,
              closest.status == nil || closest.status == "200",
              let snapshotURL = URL(string: closest.url) else { return nil }
        return Snapshot(url: snapshotURL, capturedAt: parseTimestamp(closest.timestamp) ?? .distantPast)
    }

    /// Wayback timestamps look like `20240102150405`.
    private static func parseTimestamp(_ value: String) -> Date? {
        guard value.count == 14, let year = Int(value.prefix(4)) else { return nil }
        var components = DateComponents()
        components.year = year
        components.month = Int(value.dropFirst(4).prefix(2))
        components.day = Int(value.dropFirst(6).prefix(2))
        components.hour = Int(value.dropFirst(8).prefix(2))
        components.minute = Int(value.dropFirst(10).prefix(2))
        components.second = Int(value.dropFirst(12).prefix(2))
        guard let date = Calendar(identifier: .gregorian).date(from: components) else {
            return nil
        }
        return date
    }
}
