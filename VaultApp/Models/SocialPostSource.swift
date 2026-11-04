import Foundation

/// The platform and account a saved post came from, derived from the post's
/// own URL and title so folders can group posts without any stored metadata.
struct SocialPostSource: Hashable, Sendable {
    let platform: SocialPostPlatform
    /// Lowercased account key, without a leading "@".
    let accountKey: String?
    let accountTitle: String?

    init?(entry: VaultEntry) {
        guard entry.isArchivableSocialPost else { return nil }
        let rawURL = (entry.sourceURL ?? entry.originalName).trimmingCharacters(in: .whitespacesAndNewlines)
        let url = URL(string: rawURL)
        guard let platform = url.flatMap(SocialPostPlatform.init(url:))
                ?? SocialPostPlatform(nameHint: entry.originalName) else { return nil }
        self.platform = platform
        let account = Self.handle(fromTitle: entry.linkTitle)
            ?? url.flatMap { Self.account(from: $0, platform: platform) }
            ?? (entry.isSocialPostArchive ? Self.handle(fromArchiveName: entry.originalName, platform: platform) : nil)
        accountKey = account?.lowercased()
        accountTitle = account.map { $0.contains("/") ? $0 : "@" + $0 }
    }

    private static let handleCharacters = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._-"))

    private static func clean(_ value: Substring) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 40,
              trimmed.unicodeScalars.allSatisfy(handleCharacters.contains) else { return nil }
        return trimmed
    }

    /// Archived posts are titled "Name (@handle)" or "@handle".
    static func handle(fromTitle title: String?) -> String? {
        guard var title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else { return nil }
        if title.hasSuffix(")"), let open = title.range(of: "(@", options: .backwards) {
            title = String(title[open.upperBound...].dropLast())
            return clean(Substring(title))
        }
        if title.hasPrefix("@") { return clean(title.dropFirst()) }
        return nil
    }

    static func account(from url: URL, platform: SocialPostPlatform) -> String? {
        let parts = url.pathComponents.filter { $0 != "/" }
        guard let first = parts.first else { return nil }
        switch platform {
        case .x:
            guard parts.count >= 2, parts[1] == "status",
                  !["i", "home", "search"].contains(first.lowercased()) else { return nil }
            return clean(Substring(first))
        case .tiktok, .threads:
            guard first.hasPrefix("@") else { return nil }
            return clean(first.dropFirst())
        case .instagram:
            let reserved: Set<String> = ["p", "reel", "reels", "tv", "stories", "explore", "s"]
            guard !reserved.contains(first.lowercased()) else {
                if first.lowercased() == "stories", parts.count >= 2 { return clean(Substring(parts[1])) }
                return nil
            }
            return clean(Substring(first))
        case .reddit:
            guard parts.count >= 2 else { return nil }
            switch first.lowercased() {
            case "r": return clean(Substring(parts[1])).map { "r/" + $0 }
            case "u", "user": return clean(Substring(parts[1])).map { "u/" + $0 }
            default: return nil
            }
        case .tumblr:
            if let host = url.host?.lowercased(), host.hasSuffix(".tumblr.com"), !host.hasPrefix("www.") {
                return clean(Substring(host.dropLast(".tumblr.com".count)))
            }
            return clean(Substring(first))
        case .facebook:
            return nil
        }
    }

    /// Archives are named "<handle>-<postID>.ctxpost".
    static func handle(fromArchiveName name: String, platform: SocialPostPlatform) -> String? {
        let stem = URL(fileURLWithPath: name).deletingPathExtension().lastPathComponent
        guard let dash = stem.lastIndex(of: "-") else { return nil }
        let handle = stem[..<dash]
        guard handle.lowercased() != "\(platform.rawValue)-post" else { return nil }
        return clean(handle)
    }
}

enum SocialPostPlatform: String, CaseIterable, Sendable {
    case instagram, x, tiktok, reddit, threads, tumblr, facebook

    init?(url: URL) {
        guard let host = url.host?.lowercased() else { return nil }
        func matches(_ domain: String) -> Bool { host == domain || host.hasSuffix("." + domain) }
        if matches("instagram.com") { self = .instagram }
        else if matches("x.com") || matches("twitter.com") { self = .x }
        else if matches("tiktok.com") { self = .tiktok }
        else if matches("reddit.com") || matches("redd.it") { self = .reddit }
        else if matches("threads.net") || matches("threads.com") { self = .threads }
        else if matches("tumblr.com") { self = .tumblr }
        else if matches("facebook.com") || matches("fb.watch") { self = .facebook }
        else { return nil }
    }

    init?(nameHint: String) {
        let lower = nameHint.lowercased()
        guard let match = Self.allCases.first(where: { lower.contains($0.hostHint) }) else { return nil }
        self = match
    }

    private var hostHint: String {
        switch self {
        case .instagram: "instagram.com"
        case .x: "x.com"
        case .tiktok: "tiktok.com"
        case .reddit: "reddit.com"
        case .threads: "threads.net"
        case .tumblr: "tumblr.com"
        case .facebook: "facebook.com"
        }
    }

    var title: String {
        switch self {
        case .instagram: "Instagram"
        case .x: "X"
        case .tiktok: "TikTok"
        case .reddit: "Reddit"
        case .threads: "Threads"
        case .tumblr: "Tumblr"
        case .facebook: "Facebook"
        }
    }

    var systemImage: String {
        switch self {
        case .instagram: "camera.fill"
        case .x: "xmark"
        case .tiktok: "music.note"
        case .reddit: "bubble.left.and.bubble.right.fill"
        case .threads: "at"
        case .tumblr: "text.quote"
        case .facebook: "person.2.fill"
        }
    }
}

/// The platform pill, and optionally one of its account pills, chosen inside a folder.
struct SocialSourceSelection: Hashable, Sendable {
    let platform: SocialPostPlatform
    var accountKey: String?

    var key: String { platform.rawValue + "/" + (accountKey ?? "") }
}

struct SocialSourceGroup: Identifiable, Sendable {
    struct Account: Identifiable, Sendable {
        let key: String
        let title: String
        let count: Int
        var id: String { key }
    }

    let platform: SocialPostPlatform
    let count: Int
    let accounts: [Account]
    var id: String { platform.rawValue }

    static func make(from sources: [SocialPostSource]) -> [SocialSourceGroup] {
        var counts: [SocialPostPlatform: Int] = [:]
        var accounts: [SocialPostPlatform: [String: (title: String, count: Int)]] = [:]
        for source in sources {
            counts[source.platform, default: 0] += 1
            if let key = source.accountKey, let title = source.accountTitle {
                accounts[source.platform, default: [:]][key, default: (title, 0)].count += 1
            }
        }
        return counts
            .map { platform, count in
                let list = (accounts[platform] ?? [:])
                    .map { Account(key: $0.key, title: $0.value.title, count: $0.value.count) }
                    .sorted { $0.count != $1.count ? $0.count > $1.count : $0.title.localizedStandardCompare($1.title) == .orderedAscending }
                return SocialSourceGroup(platform: platform, count: count, accounts: list)
            }
            .sorted { $0.count != $1.count ? $0.count > $1.count : $0.platform.title < $1.platform.title }
    }
}
