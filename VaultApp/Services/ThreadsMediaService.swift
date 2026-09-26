import Foundation

struct ThreadsPostMedia: Equatable {
    let postID: String
    let author: String
    let handle: String?
    let authorAvatarURL: URL?
    let text: String
    let postedAt: Date?
    let sourceURL: URL
    let media: [SocialPostMediaReference]
}

/// Threads serves the full post payload only to crawler user agents. The
/// embedded item carries the caption, ordered media candidates, and the
/// timestamp; all of those belong in one archive rather than a single
/// Open Graph image.
enum ThreadsMediaService {
    private static let archiveUserAgent = "Mozilla/5.0 (compatible; Googlebot/2.1; +http://www.google.com/bot.html)"

    static func isThreadsURL(_ url: URL) -> Bool {
        let host = (url.host ?? "").lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        return host == "threads.com" || host == "threads.net"
            || host.hasSuffix(".threads.com") || host.hasSuffix(".threads.net")
    }

    static func fetchPost(for url: URL) async -> ThreadsPostMedia? {
        guard isThreadsURL(url), !Task.isCancelled else { return nil }
        let canonicalURL = await canonicalURL(for: url)
        var request = URLRequest(url: canonicalURL)
        request.setValue(archiveUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("text/html,application/xhtml+xml", forHTTPHeaderField: "Accept")
        request.timeoutInterval = 30

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let html = String(data: data, encoding: .utf8) else { return nil }
        return parseHTML(html, sourceURL: canonicalURL)
    }

    static func parseHTML(_ html: String, sourceURL: URL) -> ThreadsPostMedia? {
        guard let code = postCode(from: sourceURL) ?? firstMatch(captureCodePattern, in: html) else { return nil }
        guard let item = itemWindow(in: html, code: code) else { return nil }

        let caption = jsonUnescape(firstMatch(#""caption":\{"text":"(.*?)""#, in: item) ?? "")
        let postedAt = firstMatch(#""taken_at":(\d+)"#, in: item).flatMap { TimeInterval($0) }
            .map { Date(timeIntervalSince1970: $0) }
        let usernameRange = html.range(of: #""username":"([^"]+)""#, options: .regularExpression)
        let username = usernameRange.flatMap { capture(in: String(html[$0]), after: #""username":""#) }
        let avatarURL = usernameRange.flatMap {
            lastMatch(#""profile_pic_url":"(.*?)""#, in: String(html[html.startIndex..<$0.lowerBound]))
        }.map(jsonUnescape).flatMap(URL.init(string:))
        let displayName = cleanDisplayName(ogTitle(in: html)) ?? username ?? "Threads"
        let media = parseMedia(in: item)

        guard !media.isEmpty || !caption.isEmpty else { return nil }
        return ThreadsPostMedia(
            postID: code,
            author: displayName,
            handle: username,
            authorAvatarURL: avatarURL,
            text: caption,
            postedAt: postedAt,
            sourceURL: canonicalPostURL(username: username, code: code, fallback: sourceURL),
            media: media
        )
    }

    static func canonicalURL(for url: URL) async -> URL {
        guard isThreadsURL(url), postCode(from: url) == nil else { return url }
        var request = URLRequest(url: url)
        request.setValue(archiveUserAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 20
        if let (_, response) = try? await URLSession.shared.data(for: request),
           let finalURL = response.url, isThreadsURL(finalURL) {
            return finalURL
        }
        return url
    }

    static func postCode(from url: URL) -> String? {
        guard isThreadsURL(url) else { return nil }
        let components = url.pathComponents.filter { $0 != "/" }
        guard let postIndex = components.firstIndex(where: { $0.caseInsensitiveCompare("post") == .orderedSame }),
              components.indices.contains(postIndex + 1), !components[postIndex + 1].isEmpty else { return nil }
        return components[postIndex + 1]
    }

    // MARK: Item extraction

    /// The page also embeds quoted posts with the same keys, so anchor the
    /// window on the shortcode from the URL and span from the caption through
    /// the item-level taken_at, which covers every carousel sub-item.
    private static func itemWindow(in html: String, code: String) -> String? {
        let escapedCode = NSRegularExpression.escapedPattern(for: code)
        guard let codeRange = html.range(of: "\"code\":\"\(escapedCode)\"", options: .regularExpression) else { return nil }
        let prefix = html[html.startIndex..<codeRange.lowerBound]
        let captionPattern = #""caption":\{"text":""#
        let start: String.Index
        if let captionRegex = try? NSRegularExpression(pattern: captionPattern),
           let match = captionRegex.matches(in: String(prefix), range: NSRange(prefix.startIndex..., in: prefix)).last,
           let matchRange = Range(match.range, in: prefix) {
            start = matchRange.lowerBound
        } else {
            start = html.index(codeRange.lowerBound, offsetBy: -2_000, limitedBy: html.startIndex) ?? html.startIndex
        }
        let suffix = html[codeRange.upperBound...]
        let end = suffix.range(of: #""taken_at":\d+"#, options: .regularExpression)?.upperBound
            ?? codeRange.upperBound
        return String(html[start..<end])
    }

    private static func parseMedia(in item: String) -> [SocialPostMediaReference] {
        var events: [(position: Int, reference: SocialPostMediaReference)] = []
        var seen = Set<String>()
        func reference(_ pattern: String, kind: SocialPostMediaKind, at match: Range<String.Index>) {
            let tail = String(item[match.upperBound...])
            guard let rawURL = firstMatch(#""url":"(.*?)""#, in: tail),
                  let url = URL(string: jsonUnescape(rawURL)),
                  seen.insert(url.absoluteString).inserted else { return }
            events.append((match.lowerBound.utf16Offset(in: item), SocialPostMediaReference(
                kind: kind,
                url: url,
                thumbnailURL: nil,
                width: Int(firstMatch(#""width":(\d+)"#, in: tail) ?? ""),
                height: Int(firstMatch(#""height":(\d+)"#, in: tail) ?? "")
            )))
        }
        for match in item.matchesOf(#""image_versions2":\{"candidates":\[\{"#) {
            reference(#""url":"(.*?)""#, kind: .photo, at: match)
        }
        for match in item.matchesOf(#""video_versions":\[\{"#) {
            reference(#""url":"(.*?)""#, kind: .video, at: match)
        }

        events.sort { $0.position < $1.position }
        var media: [SocialPostMediaReference] = []
        var pendingPhoto: SocialPostMediaReference?
        for event in events {
            if event.reference.kind == .photo {
                if let photo = pendingPhoto { media.append(photo) }
                pendingPhoto = event.reference
                continue
            }
            // Video items carry a cover frame first; it becomes the poster.
            media.append(SocialPostMediaReference(
                kind: .video,
                url: event.reference.url,
                thumbnailURL: pendingPhoto?.url,
                width: event.reference.width,
                height: event.reference.height
            ))
            pendingPhoto = nil
        }
        if let photo = pendingPhoto { media.append(photo) }
        return media
    }

    // MARK: Text helpers

    private static let captureCodePattern = #""code":"([A-Za-z0-9]{8,})""#

    private static func firstMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func lastMatch(_ pattern: String, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.dotMatchesLineSeparators]),
              let match = regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).last,
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else { return nil }
        return String(text[range])
    }

    private static func capture(in match: String, after lead: String) -> String? {
        guard let leadRange = match.range(of: lead, options: .regularExpression) else { return nil }
        var start = leadRange.upperBound
        var end = match.endIndex
        if start < end, match[start] == "\"" { start = match.index(after: start) }
        if end > start, match[match.index(before: end)] == "\"" { end = match.index(before: end) }
        guard start < end else { return nil }
        return String(match[start..<end])
    }

    private static func ogTitle(in html: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #"<meta[^>]+property="og:title"[^>]+content="([^"]*)""#),
              let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: html) else { return nil }
        return htmlDecode(String(html[range]))
    }

    private static func cleanDisplayName(_ title: String?) -> String? {
        guard var name = title?.replacingOccurrences(of: "\u{200E}", with: "") else { return nil }
        name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = name.range(of: " (@") else { return name.isEmpty ? nil : name }
        let trimmed = String(name[..<range.lowerBound]).trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func canonicalPostURL(username: String?, code: String, fallback: URL) -> URL {
        if let username, let url = URL(string: "https://www.threads.com/@\(username)/post/\(code)") {
            return url
        }
        var components = URLComponents(url: fallback, resolvingAgainstBaseURL: false)
        components?.query = nil
        return components?.url ?? fallback
    }

    private static func jsonUnescape(_ raw: String) -> String {
        guard raw.contains("\\") else { return raw }
        var output = ""
        var iterator = raw.makeIterator()
        while let character = iterator.next() {
            guard character == "\\", let next = iterator.next() else {
                output.append(character)
                continue
            }
            switch next {
            case "n": output.append("\n")
            case "t": output.append("\t")
            case "r": output.append("\r")
            case "b": output.append("\u{0008}")
            case "f": output.append("\u{000C}")
            case "u":
                var hex = ""
                for _ in 0..<4 {
                    guard let digit = iterator.next() else { break }
                    hex.append(digit)
                }
                if let scalar = UInt32(hex, radix: 16), let unicode = Unicode.Scalar(scalar) {
                    output.append(Character(unicode))
                } else {
                    output.append("u")
                    output.append(contentsOf: hex)
                }
            default: output.append(next)
            }
        }
        return output
    }

    private static func htmlDecode(_ raw: String) -> String {
        var output = ""
        var index = raw.startIndex
        while let amp = raw[index...].firstIndex(of: "&") {
            output += raw[index..<amp]
            guard let semi = raw[amp...].firstIndex(of: ";"), raw.distance(from: amp, to: semi) <= 10 else {
                output.append("&")
                index = raw.index(after: amp)
                continue
            }
            let entity = String(raw[raw.index(after: amp)..<semi])
            if entity.hasPrefix("#x") || entity.hasPrefix("#X"), let scalar = UInt32(entity.dropFirst(2), radix: 16),
               let unicode = Unicode.Scalar(scalar) {
                output.append(Character(unicode))
            } else if entity.hasPrefix("#"), let scalar = UInt32(entity.dropFirst()),
                      let unicode = Unicode.Scalar(scalar) {
                output.append(Character(unicode))
            } else {
                switch entity {
                case "amp": output.append("&")
                case "quot": output.append("\"")
                case "lt": output.append("<")
                case "gt": output.append(">")
                case "apos": output.append("'")
                default: output += raw[amp...semi]
                }
            }
            index = raw.index(after: semi)
        }
        output += raw[index...]
        return output
    }
}

private extension String {
    func matchesOf(_ pattern: String) -> [Range<String.Index>] {
        guard let regex = try? NSRegularExpression(
            pattern: pattern,
            options: [.dotMatchesLineSeparators]
        ) else { return [] }
        return regex.matches(in: self, range: NSRange(startIndex..., in: self)).compactMap {
            Range($0.range, in: self)
        }
    }
}
