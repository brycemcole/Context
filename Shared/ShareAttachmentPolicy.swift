import Foundation
import UniformTypeIdentifiers

enum ShareAttachmentPolicy {
    static func firstWebURL(in text: String) -> URL? {
        preferredWebURL(from: webURLs(in: text))
    }

    static func webURLs(in text: String) -> [URL] {
        let decoded = text.replacingOccurrences(of: "&amp;", with: "&")
        let candidates = decoded.split(whereSeparator: { $0.isWhitespace }).map(String.init)
        var urls: [URL] = []
        for candidate in candidates {
            let trimmed = candidate.trimmingCharacters(in: CharacterSet(charactersIn: "<>()[]{}\"',.!?"))
            guard let url = URL(string: trimmed),
                  let scheme = url.scheme?.lowercased(),
                  ["http", "https"].contains(scheme) else { continue }
            if !urls.contains(url) { urls.append(url) }
        }
        return urls
    }

    static func preferredWebURL(from urls: [URL], sourceHint: String? = nil) -> URL? {
        if sourceHint?.localizedCaseInsensitiveContains("reddit") == true,
           let redditPost = urls.first(where: isRedditPostURL) {
            return redditPost
        }
        if sourceHint?.localizedCaseInsensitiveContains("instagram") == true,
           let instagramPost = urls.first(where: isInstagramPostURL) {
            return instagramPost
        }
        if sourceHint?.localizedCaseInsensitiveContains("tumblr") == true,
           let tumblrPost = urls.first(where: isTumblrPostURL) {
            return tumblrPost
        }
        if sourceHint?.localizedCaseInsensitiveContains("threads") == true,
           let threadsPost = urls.first(where: isThreadsPostURL) {
            return threadsPost
        }
        if sourceHint?.localizedCaseInsensitiveContains("tiktok") == true,
           let tiktokPost = urls.first(where: isTikTokPostURL) {
            return tiktokPost
        }
        return urls.first(where: isArchivablePostURL) ?? urls.first
    }

    static func preferredSharedPostURL(
        directURLs: [URL],
        metadataURLs: [URL],
        sourceHint: String? = nil
    ) -> URL? {
        let directPosts = directURLs.filter(isArchivablePostURL)
        if !directPosts.isEmpty {
            return preferredWebURL(from: directPosts, sourceHint: sourceHint)
        }
        return preferredWebURL(from: metadataURLs + directURLs, sourceHint: sourceHint)
    }

    private static func isRedditPostURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return (host == "reddit.com" || host == "m.reddit.com" || host == "old.reddit.com"
            || host == "redd.it" || host.hasSuffix(".reddit.com"))
            && isArchivablePostURL(url)
    }

    private static func isInstagramPostURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return (host == "instagram.com" || host == "m.instagram.com" || host == "instagr.am")
            && isArchivablePostURL(url)
    }

    private static func isTumblrPostURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return (host == "tumblr.com" || host == "m.tumblr.com" || host.hasSuffix(".tumblr.com"))
            && isArchivablePostURL(url)
    }

    private static func isThreadsPostURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().replacingOccurrences(of: "www.", with: "")
        return (host == "threads.com" || host == "threads.net")
            && isArchivablePostURL(url)
    }

    private static func isTikTokPostURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        return (host == "tiktok.com" || host.hasSuffix(".tiktok.com"))
            && isArchivablePostURL(url)
    }

    static func isArchivablePostURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased()
        let xHosts = Set([
            "x.com", "www.x.com", "mobile.x.com",
            "twitter.com", "www.twitter.com", "mobile.twitter.com"
        ])
        let components = url.pathComponents.filter { $0 != "/" }
        if xHosts.contains(host),
           let statusIndex = components.firstIndex(where: { $0.caseInsensitiveCompare("status") == .orderedSame }),
           components.indices.contains(statusIndex + 1) {
            return !components[statusIndex + 1].isEmpty
                && components[statusIndex + 1].allSatisfy(\.isNumber)
        }

        let normalizedHost = host.replacingOccurrences(of: "www.", with: "")
        if normalizedHost == "instagram.com" || normalizedHost == "m.instagram.com" || normalizedHost == "instagr.am" {
            for (index, component) in components.enumerated() {
                let type = component.lowercased()
                if ["p", "reel", "reels", "tv"].contains(type) {
                    guard components.indices.contains(index + 1), !components[index + 1].isEmpty else { return false }
                    // `/reels/audio/<id>/` and the sibling browsing surfaces are
                    // not posts, so they never enter the archive pipeline.
                    if type == "reels",
                       ["audio", "trending", "explore", "search"].contains(components[index + 1].lowercased()) {
                        return false
                    }
                    return true
                }
                if type == "share" {
                    if components.indices.contains(index + 2),
                       ["p", "reel", "reels", "tv", "post"].contains(components[index + 1].lowercased()),
                       !components[index + 2].isEmpty {
                        return true
                    }
                    // A few Instagram clients emit /share/<opaque-token>/ and
                    // rely on the page redirect to identify the post.
                    return components.indices.contains(index + 1) && !components[index + 1].isEmpty
                }
                if type == "stories" {
                    // /stories/<user>/<story-id>/ and /stories/highlights/<id>/
                    return components.indices.contains(index + 2) && !components[index + 2].isEmpty
                }
                if type == "s" {
                    // Legacy short share links: /s/<opaque-token>/.
                    return components.indices.contains(index + 1) && !components[index + 1].isEmpty
                }
            }
            return false
        }

        if normalizedHost == "tumblr.com" || normalizedHost == "m.tumblr.com" || normalizedHost.hasSuffix(".tumblr.com") {
            // CDN/media URLs are attachments, not post pages. A post can be
            // hosted on a custom blog subdomain or under www.tumblr.com.
            let mediaHost = normalizedHost == "media.tumblr.com"
                || normalizedHost == "static.tumblr.com"
                || normalizedHost.hasSuffix(".media.tumblr.com")
                || normalizedHost == "va.media.tumblr.com"
                || normalizedHost == "vtt.tumblr.com"
            guard !mediaHost else { return false }
            guard !components.isEmpty else { return false }
            if let postIndex = components.firstIndex(where: { $0.caseInsensitiveCompare("post") == .orderedSame }) {
                return components.indices.contains(postIndex + 1) && !components[postIndex + 1].isEmpty
            }
            // www.tumblr.com/<blog>/<post-id>/... and custom-blog.tumblr.com/post/...
            return components.count >= 2
        }

        if normalizedHost == "redd.it" { return components.last?.isEmpty == false }
        if normalizedHost == "tiktok.com" || normalizedHost.hasSuffix(".tiktok.com") {
            // vm./vt. and /t/<token> share links redirect to /@user/video/<id>.
            if normalizedHost.hasPrefix("vm.") || normalizedHost.hasPrefix("vt.") {
                return components.first?.isEmpty == false
            }
            let lower = components.map { $0.lowercased() }
            if lower.first == "t" { return components.count > 1 && !components[1].isEmpty }
            for (index, component) in lower.enumerated()
            where ["video", "photo", "v2", "v"].contains(component) && components.indices.contains(index + 1) {
                let id = components[index + 1].replacingOccurrences(of: ".html", with: "")
                if !id.isEmpty, id.allSatisfy(\.isNumber) { return true }
            }
            return false
        }
        if normalizedHost == "threads.com" || normalizedHost == "threads.net" {
            // Share links (/share/<token>/) redirect server-side to the
            // canonical @user/post/<code> path.
            if components.first?.lowercased() == "share" {
                return components.count > 1 && !components[1].isEmpty
            }
            return components.count >= 3
                && components[1].caseInsensitiveCompare("post") == .orderedSame
                && !components[2].isEmpty
        }
        if normalizedHost == "reddit.com" || normalizedHost == "m.reddit.com"
            || normalizedHost == "old.reddit.com" || normalizedHost.hasSuffix(".reddit.com") {
            // Reddit's iOS share sheet now commonly emits /r/<subreddit>/s/<token>.
            // It redirects to the canonical comments URL in the main app.
            if let shareIndex = components.firstIndex(where: { $0.caseInsensitiveCompare("s") == .orderedSame }),
               components.indices.contains(shareIndex + 1),
               !components[shareIndex + 1].isEmpty {
                return true
            }
            guard let commentsIndex = components.firstIndex(where: { $0.caseInsensitiveCompare("comments") == .orderedSame }) else {
                return false
            }
            return components.indices.contains(commentsIndex + 1)
                && !components[commentsIndex + 1].isEmpty
        }
        return false
    }

    static func preferredMediaTypeIdentifier(in identifiers: [String]) -> String? {
        let types = identifiers.compactMap(UTType.init)
        return types.first(where: { $0.conforms(to: .movie) || $0.conforms(to: .video) })?.identifier
            ?? types.first(where: { $0.conforms(to: .image) })?.identifier
    }

    static func shouldPreferMedia(for providerTypeIdentifiers: [[String]]) -> Bool {
        providerTypeIdentifiers.filter { preferredMediaTypeIdentifier(in: $0) != nil }.count > 1
    }

    static func preferredTypeIdentifier(in identifiers: [String]) -> String {
        let types = identifiers.compactMap(UTType.init)
        let preferred: [UTType] = [.image, .movie, .video, .pdf, .url, .plainText, .data]
        for wanted in preferred {
            if let actual = types.first(where: { $0.conforms(to: wanted) }) {
                return actual.identifier
            }
        }
        return identifiers.first ?? UTType.data.identifier
    }
}
