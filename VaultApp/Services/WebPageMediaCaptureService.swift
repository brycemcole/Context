import CryptoKit
import Foundation
import WebKit

struct WebPageMediaCapture: Equatable, Sendable {
    struct Item: Equatable, Sendable {
        let kind: SocialPostMediaKind
        let url: URL
        let posterURL: URL?
        let width: Int?
        let height: Int?
    }

    let pageURL: URL
    let title: String
    let siteName: String?
    let summary: String
    let textLength: Int
    let media: [Item]
    let hasUnsavableVideo: Bool
    /// The page's own video: declared in its metadata or its dominant player.
    var primaryVideoURL: URL? = nil

    var primaryVideo: Item? {
        guard let primaryVideoURL else { return nil }
        return media.first { $0.kind == .video && $0.url == primaryVideoURL }
    }
}

enum WebPageLinkConversion: Equatable, Sendable {
    case singleMedia(WebPageMediaCapture.Item)
    case pageArchive
    case keepLink
}

enum WebPageMediaCaptureService {
    static let maximumArchivedMedia = 80
    static let singleMediaTextLimit = 1_200
    static let galleryTextLimit = 4_000
    static let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"

    static func classify(_ capture: WebPageMediaCapture) -> WebPageLinkConversion {
        let media = capture.media
        guard !media.isEmpty else { return .keepLink }
        // A YouTube-style player streams through blob:/HLS URLs Context cannot
        // save. Its poster alone would misrepresent the link as a photo.
        if capture.hasUnsavableVideo, media.count == 1, media[0].kind == .photo {
            return .keepLink
        }
        if media.count == 1 {
            // An article's lone hero photo is decoration; a lone video is content.
            return media[0].kind == .video || capture.textLength <= singleMediaTextLimit
                ? .singleMedia(media[0]) : .keepLink
        }
        // Every photo and video on the page, with the page's main video first.
        return .pageArchive
    }

    static func parse(_ json: String, pageURL: URL) -> WebPageMediaCapture? {
        guard let data = json.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let finalURL = (object["url"] as? String).flatMap(URL.init(string:)) ?? pageURL
        var seen: Set<String> = []
        var media: [WebPageMediaCapture.Item] = []
        for raw in object["media"] as? [[String: Any]] ?? [] {
            guard media.count < maximumArchivedMedia,
                  let string = raw["url"] as? String,
                  let url = URL(string: string),
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  seen.insert(url.absoluteString).inserted else { continue }
            let kind: SocialPostMediaKind = (raw["kind"] as? String) == "video" ? .video : .photo
            media.append(WebPageMediaCapture.Item(
                kind: kind,
                url: url,
                posterURL: (raw["poster"] as? String).flatMap(URL.init(string:)),
                width: (raw["w"] as? NSNumber)?.intValue,
                height: (raw["h"] as? NSNumber)?.intValue
            ))
        }
        let primaryURL = (object["primary"] as? String).flatMap(URL.init(string:))
        if let primaryURL, let index = media.firstIndex(where: { $0.kind == .video && $0.url == primaryURL }), index > 0 {
            media.insert(media.remove(at: index), at: 0)
        }
        let title = (object["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let siteName = (object["site"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return WebPageMediaCapture(
            pageURL: finalURL,
            title: title,
            siteName: siteName?.isEmpty == false ? siteName : nil,
            summary: (object["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "",
            textLength: (object["textLength"] as? NSNumber)?.intValue ?? 0,
            media: media,
            hasUnsavableVideo: ((object["unsavableVideos"] as? NSNumber)?.intValue ?? 0) > 0,
            primaryVideoURL: primaryURL.flatMap { url in media.contains { $0.kind == .video && $0.url == url } ? url : nil }
        )
    }

    static func archiveMetadata(for capture: WebPageMediaCapture) -> SocialPostMetadata {
        let host = capture.pageURL.host?.replacingOccurrences(of: "www.", with: "") ?? "Web"
        let site = capture.siteName ?? host
        let title = capture.title.isEmpty ? site : capture.title
        var paragraphs: [String] = []
        for paragraph in [capture.title, capture.summary] where !paragraph.isEmpty && !paragraphs.contains(paragraph) {
            paragraphs.append(paragraph)
        }
        let digest = SHA256.hash(data: Data(capture.pageURL.absoluteString.utf8))
        let postID = digest.prefix(6).map { String(format: "%02x", $0) }.joined()
        return SocialPostMetadata(
            platform: site,
            sourceURL: capture.pageURL,
            postID: postID,
            authorDisplayName: title,
            authorHandle: nil,
            authorProfileURL: nil,
            authorAvatarURL: nil,
            text: paragraphs.joined(separator: "\n\n"),
            postedAt: nil,
            media: capture.media.map {
                SocialPostMediaReference(
                    kind: $0.kind,
                    url: $0.url,
                    thumbnailURL: $0.posterURL,
                    width: $0.width,
                    height: $0.height
                )
            }
        )
    }

    @MainActor
    static func capture(url: URL, timeout: Duration = .seconds(25)) async -> WebPageMediaCapture? {
        let loader = WebPageMediaLoader(url: url)
        let deadline = Task { @MainActor in
            try? await Task.sleep(for: timeout)
            loader.cancel()
        }
        defer {
            deadline.cancel()
            loader.cancel()
        }
        return await withTaskCancellationHandler {
            await loader.run()
        } onCancel: {
            Task { @MainActor in loader.cancel() }
        }
    }

    static let scrollScript = """
    const pause = ms => new Promise(r => setTimeout(r, ms));
    let last = -1;
    for (let step = 0; step < 14; step++) {
      window.scrollBy(0, Math.max(window.innerHeight * 0.9, 400));
      await pause(220);
      const y = window.scrollY;
      if (y === last) break;
      last = y;
    }
    await pause(350);
    window.scrollTo(0, 0);
    await pause(250);
    return true;
    """

    static let collectScript = """
    (() => {
      const abs = u => { try { return new URL(u, document.baseURI).href; } catch (e) { return null; } };
      const httpish = u => !!u && /^https?:/i.test(u);
      const stream = u => /\\.(m3u8|mpd)(\\?|#|$)/i.test(u || '');
      const imageFile = /\\.(jpe?g|png|gif|webp|heic|heif|avif)(\\?|#|$)/i;
      const videoFile = /\\.(mp4|m4v|mov|webm)(\\?|#|$)/i;
      const vector = /\\.svg(\\?|#|$)/i;
      const largest = set => {
        if (!set) return null;
        let best = null, score = -1;
        for (const part of set.split(',')) {
          const bits = part.trim().split(/\\s+/);
          if (!bits[0]) continue;
          const n = parseFloat(bits[1] || '1');
          const s = isNaN(n) ? 1 : n;
          if (s >= score) { score = s; best = bits[0]; }
        }
        return best ? abs(best) : null;
      };
      const media = [], seen = new Set();
      let unsavable = 0;
      let primary = null, primaryArea = 0;
      const push = (kind, url, poster, w, h) => {
        if (!httpish(url) || seen.has(url)) return;
        seen.add(url);
        media.push({ kind, url, poster: httpish(poster) ? poster : null, w: w || null, h: h || null });
      };
      const meta = n => { const e = document.querySelector(`meta[property="${n}"], meta[name="${n}"]`); return e ? (e.getAttribute('content') || '') : ''; };
      const fileVideo = u => httpish(u) && !stream(u) && videoFile.test(u);
      const declared = [];
      for (const n of ['og:video:secure_url', 'og:video:url', 'og:video', 'twitter:player:stream']) {
        const u = abs(meta(n));
        if (u && fileVideo(u) && !/\\.(html?|php)(\\?|#|$)/i.test(u)) declared.push(u);
      }
      const walk = node => {
        if (!node || typeof node !== 'object') return;
        if (Array.isArray(node)) { node.forEach(walk); return; }
        const type = [].concat(node['@type'] || []).join(' ');
        if (/VideoObject/i.test(type) && typeof node.contentUrl === 'string') {
          const u = abs(node.contentUrl);
          if (u && httpish(u) && !stream(u)) declared.push(u);
        }
        for (const k in node) if (k !== 'contentUrl') walk(node[k]);
      };
      for (const s of document.querySelectorAll('script[type="application/ld+json"]')) {
        try { walk(JSON.parse(s.textContent)); } catch (e) {}
      }
      for (const v of document.querySelectorAll('video')) {
        const r = v.getBoundingClientRect();
        const sources = [v.currentSrc, v.getAttribute('src'), ...Array.from(v.querySelectorAll('source')).map(s => s.getAttribute('src'))]
          .filter(Boolean).map(abs);
        const file = sources.find(u => httpish(u) && !stream(u));
        if (file) {
          push('video', file, v.poster ? abs(v.poster) : null, v.videoWidth || Math.round(r.width), v.videoHeight || Math.round(r.height));
          const area = r.width * r.height;
          if (r.width >= 200 && area > primaryArea) { primaryArea = area; primary = file; }
        } else if (r.width >= 120 || sources.length) unsavable++;
      }
      for (const u of declared) push('video', u, abs(meta('og:image')), null, null);
      if (declared.length) primary = declared[0];
      // Script-driven players fetch a progressive file without a <video src>.
      for (const e of performance.getEntriesByType('resource')) {
        if (videoFile.test(e.name) && !stream(e.name)) { push('video', e.name, null, null, null); primary = primary || e.name; }
      }
      for (const f of document.querySelectorAll('iframe')) {
        const r = f.getBoundingClientRect();
        if (r.width >= 200 && /youtube|youtu\\.be|vimeo|player|embed|dailymotion|twitch|streamable/i.test(f.src || '')) unsavable++;
      }
      for (const img of document.images) {
        const r = img.getBoundingClientRect();
        const nw = img.naturalWidth, nh = img.naturalHeight;
        if (nw < 200 || nh < 200 || (r.width < 120 && r.height < 120)) continue;
        let src = img.currentSrc || img.src;
        const picture = img.closest('picture');
        const candidates = [largest(img.getAttribute('srcset'))];
        if (picture) for (const s of picture.querySelectorAll('source')) candidates.push(largest(s.getAttribute('srcset')));
        for (const c of candidates) if (httpish(c) && !vector.test(c)) { src = c; break; }
        const link = img.closest('a[href]');
        if (link && imageFile.test(link.href)) src = link.href;
        src = abs(src);
        if (!src || vector.test(src)) continue;
        push('photo', src, null, nw, nh);
      }
      for (const a of document.querySelectorAll('a[href]')) {
        if (videoFile.test(a.href)) push('video', abs(a.href), null, null, null);
      }
      const root = document.querySelector('article, main, [role=main]') || document.body;
      const text = ((root && root.innerText) || '').replace(/\\n{3,}/g, '\\n\\n').trim();
      // Prose, including collapsed sections, separates articles from photo
      // pages whose chrome, captions, or license tables are text-heavy.
      let prose = 0;
      for (const p of document.querySelectorAll('p, blockquote, article li')) prose += (p.textContent || '').trim().length;
      return JSON.stringify({
        url: location.href,
        title: meta('og:title') || document.title || '',
        site: meta('og:site_name'),
        summary: meta('og:description') || meta('description') || text.slice(0, 600),
        textLength: prose,
        unsavableVideos: unsavable,
        primary,
        media
      });
    })()
    """
}

@MainActor
private final class WebPageMediaLoader: NSObject, WKNavigationDelegate {
    private let url: URL
    private var webView: WKWebView?
    private var loadContinuation: CheckedContinuation<Bool, Never>?
    private var isCancelled = false

    init(url: URL) {
        self.url = url
    }

    func run() async -> WebPageMediaCapture? {
        guard !isCancelled else { return nil }
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        configuration.allowsInlineMediaPlayback = true
        configuration.mediaTypesRequiringUserActionForPlayback = .all
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 844), configuration: configuration)
        webView.customUserAgent = WebPageMediaCaptureService.userAgent
        webView.navigationDelegate = self
        self.webView = webView

        let loaded = await withCheckedContinuation { continuation in
            loadContinuation = continuation
            webView.load(URLRequest(url: url, timeoutInterval: 20))
        }
        guard loaded, !isCancelled else { return nil }
        try? await Task.sleep(for: .milliseconds(700))
        guard !isCancelled else { return nil }
        _ = try? await webView.callAsyncJavaScript(
            WebPageMediaCaptureService.scrollScript,
            arguments: [:],
            in: nil,
            contentWorld: .defaultClient
        )
        guard !isCancelled,
              let json = try? await webView.evaluateJavaScript(WebPageMediaCaptureService.collectScript) as? String else {
            return nil
        }
        return WebPageMediaCaptureService.parse(json, pageURL: webView.url ?? url)
    }

    func cancel() {
        guard !isCancelled else { return }
        isCancelled = true
        webView?.stopLoading()
        webView?.navigationDelegate = nil
        finishLoad(false)
    }

    private func finishLoad(_ success: Bool) {
        loadContinuation?.resume(returning: success)
        loadContinuation = nil
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        finishLoad(true)
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finishLoad(false)
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        finishLoad(false)
    }

    func webView(
        _ webView: WKWebView,
        decidePolicyFor navigationAction: WKNavigationAction
    ) async -> WKNavigationActionPolicy {
        guard let scheme = navigationAction.request.url?.scheme?.lowercased() else { return .cancel }
        return ["http", "https", "about", "data", "blob"].contains(scheme) ? .allow : .cancel
    }
}
