import Foundation

actor MangaRateLimiter {
    static let shared = MangaRateLimiter()
    static let api = MangaRateLimiter()

    private var nextStart = Date.distantPast
    private var cooldownUntil = Date.distantPast
    private let minGap: TimeInterval

    init(minGap: TimeInterval = 0.4) {
        self.minGap = minGap
    }

    func wait() async -> Bool {
        while !Task.isCancelled {
            let now = Date()
            let deadline = max(nextStart, cooldownUntil)
            if deadline <= now {
                nextStart = now.addingTimeInterval(minGap)
                return true
            }
            do {
                try await Task.sleep(for: .seconds(deadline.timeIntervalSince(now)))
            } catch {
                return false
            }
        }
        return false
    }

    func backoff(retryAfter: TimeInterval?) {
        cooldownUntil = max(cooldownUntil, Date().addingTimeInterval(max(retryAfter ?? 5, 0)))
    }

    static func retryDelay(for response: HTTPURLResponse, now: Date = Date()) -> TimeInterval? {
        var delays: [TimeInterval] = []
        if let value = response.value(forHTTPHeaderField: "Retry-After") {
            if let seconds = Double(value), seconds.isFinite {
                delays.append(seconds)
            } else {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.timeZone = TimeZone(secondsFromGMT: 0)
                formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                if let date = formatter.date(from: value) {
                    delays.append(date.timeIntervalSince(now))
                }
            }
        }
        if let value = response.value(forHTTPHeaderField: "X-RateLimit-Retry-After"),
           let timestamp = Double(value), timestamp.isFinite {
            delays.append(timestamp - now.timeIntervalSince1970)
        }
        return delays.max().map { max(0, $0) }
    }

    func reset() {
        nextStart = .distantPast
    }
}
