#!/usr/bin/env swift
// Runs the app's rich capture script against live product pages in macOS
// WebKit, the same engine the iOS app uses, and records what product details
// it found. Development tool only; not part of any target.
//
//   swift scripts/product_capture_probe.swift urls.txt results.jsonl [parallel]
//
// urls.txt holds one URL per line (blank lines and # comments are skipped).
// Each output line is JSON: url, finalURL, title, siteName, product, error, seconds.

import AppKit
import Foundation
import WebKit

let arguments = CommandLine.arguments
guard arguments.count >= 3 else {
    FileHandle.standardError.write(Data("usage: product_capture_probe.swift urls.txt results.jsonl [parallel]\n".utf8))
    exit(2)
}
let scriptSource = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    .appendingPathComponent("../VaultApp/Services/WebPageCaptureScript.swift").standardized
let swiftSource = try String(contentsOf: scriptSource, encoding: .utf8)
guard let start = swiftSource.range(of: "#\"\"\"\n"), let end = swiftSource.range(of: "\"\"\"#", options: .backwards) else {
    fatalError("capture script not found in \(scriptSource.path)")
}
let captureScript = String(swiftSource[start.upperBound..<end.lowerBound])
let userAgent = "Mozilla/5.0 (iPhone; CPU iPhone OS 26_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Mobile/15E148 Safari/604.1"
let probeScript = "return JSON.stringify([document.title || '', (document.body && document.body.innerText || '').length]);"

let urls = try String(contentsOfFile: arguments[1], encoding: .utf8)
    .split(whereSeparator: \.isNewline)
    .map { $0.trimmingCharacters(in: .whitespaces) }
    .filter { !$0.isEmpty && !$0.hasPrefix("#") }
    .compactMap(URL.init(string:))
let outputURL = URL(fileURLWithPath: arguments[2])
let parallel = arguments.count > 3 ? max(1, Int(arguments[3]) ?? 4) : 4
FileManager.default.createFile(atPath: outputURL.path, contents: nil)
let output = try FileHandle(forWritingTo: outputURL)

@MainActor
final class Navigator: NSObject, WKNavigationDelegate {
    private var continuation: CheckedContinuation<String?, Never>?
    func wait() async -> String? { await withCheckedContinuation { continuation = $0 } }
    func finish(_ error: String?) { continuation?.resume(returning: error); continuation = nil }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { finish(nil) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) { finish(error.localizedDescription) }
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) { finish(error.localizedDescription) }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish("web content process terminated") }
}

@MainActor
func capture(_ url: URL) async -> [String: Any] {
    let began = Date()
    var record: [String: Any] = ["url": url.absoluteString]
    let configuration = WKWebViewConfiguration()
    configuration.websiteDataStore = .nonPersistent()
    let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 430, height: 932), configuration: configuration)
    webView.customUserAgent = userAgent
    let window = NSWindow(contentRect: CGRect(x: -2000, y: -2000, width: 430, height: 932), styleMask: [.borderless], backing: .buffered, defer: false)
    window.isReleasedWhenClosed = false
    window.contentView = webView
    window.orderBack(nil)
    let navigator = Navigator()
    webView.navigationDelegate = navigator
    defer { webView.stopLoading(); webView.navigationDelegate = nil; window.close() }
    var request = URLRequest(url: url)
    request.timeoutInterval = 25
    webView.load(request)
    let timeout = Task { @MainActor in try? await Task.sleep(for: .seconds(30)); navigator.finish("timed out") }
    if let error = await navigator.wait() { record["loadError"] = error }
    timeout.cancel()
    for attempt in 0..<10 {
        if let probe = try? await webView.callAsyncJavaScript(probeScript, contentWorld: .page) as? String,
           let parts = try? JSONSerialization.jsonObject(with: Data(probe.utf8)) as? [Any],
           let length = parts.last as? Int, length > 400, attempt >= 2 { break }
        if attempt >= 6 { break }
        try? await Task.sleep(for: .seconds(2))
    }
    try? await Task.sleep(for: .seconds(1))
    record["finalURL"] = webView.url?.absoluteString
    do {
        let json = try await webView.callAsyncJavaScript(captureScript, contentWorld: .page) as? String ?? "{}"
        let root = (try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any]) ?? [:]
        record["title"] = root["title"]
        record["siteName"] = root["siteName"]
        record["textLength"] = root["textLength"]
        record["imageBlocks"] = ((root["blocks"] as? [[String: Any]]) ?? []).filter { $0["t"] as? String == "img" }.count
        if var product = root["product"] as? [String: Any] {
            product["images"] = (product["images"] as? [Any])?.count
            product.removeValue(forKey: "description")
            record["product"] = product
        }
    } catch {
        record["error"] = error.localizedDescription
    }
    record["seconds"] = Int(Date().timeIntervalSince(began))
    return record
}

@MainActor
func run() async {
    var iterator = urls.makeIterator()
    var done = 0
    await withTaskGroup(of: [String: Any].self) { group in
        func enqueue() {
            guard let url = iterator.next() else { return }
            group.addTask { await capture(url) }
        }
        for _ in 0..<parallel { enqueue() }
        while let record = await group.next() {
            done += 1
            let product = record["product"] as? [String: Any]
            print("[\(done)/\(urls.count)] \(product == nil ? "no product" : "product") \(record["url"] ?? "")")
            if let data = try? JSONSerialization.data(withJSONObject: record, options: [.sortedKeys]) {
                output.write(data + Data("\n".utf8))
            }
            enqueue()
        }
    }
    try? output.close()
    exit(0)
}

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
Task { @MainActor in await run() }
app.run()
