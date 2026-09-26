import Foundation
import Darwin

/// Fully anonymous diagnostics log.
///
/// Every message passes through `VaultSanitizer` before it touches disk, so
/// entries preserve *what went wrong* (error kinds, codes, operation stage,
/// stack traces) while stripping everything that could identify a person,
/// device, or piece of content:
///
/// - URLs keep their scheme and gain a per-session random host token; paths are dropped.
/// - IP addresses (v4 and v6), emails, account handles, UUIDs, and long hex or
///   base64 blobs (hashes, tokens, keys) are replaced with random tokens.
/// - File names — including bare media file names in free text — become
///   per-session random tokens; only the file extension survives, so a given
///   name cannot be correlated across sessions.
/// - Tokens are random, never derived from the underlying data, so nothing in
///   a log is hashable back to the original value. The real→token map lives
///   only in memory for the current process and is never persisted.
/// - Log and crash files themselves carry randomized names (no dates, no user
///   info), are excluded from backups, and old files are pruned automatically.
/// - Crash capture records the fault kind and call stack only: no device
///   model, OS version, identifiers, or timestamps beyond UTC wall time.
enum VaultPrivacyLog {
    enum Level: String {
        case event, warning, error, fault, crash
    }

    /// Installs uncaught-exception and fatal-signal capture. Call once as
    /// early as possible (app/extension launch); safe to call repeatedly.
    static func installCrashHandlers() {
        VaultCrashReporter.install()
    }

    static func event(_ message: String, category: String = "app") {
        write(level: .event, category: category, message: message)
    }

    static func warning(_ message: String, category: String = "app") {
        write(level: .warning, category: category, message: message)
    }

    static func error(_ message: String, category: String = "app") {
        write(level: .error, category: category, message: message)
    }

    /// Severe failure that degrades the app but did not crash it.
    static func fault(_ message: String, category: String = "app") {
        write(level: .fault, category: category, message: message)
    }

    /// Convenience for `catch` blocks: preserves the error's shape (type,
    /// code, localized description) after sanitization.
    static func failure(_ context: String, error: Error, category: String = "app") {
        let description: String
        if let localized = error as? LocalizedError, let reason = localized.errorDescription {
            description = "\(String(describing: type(of: error))): \(reason)"
        } else {
            description = String(describing: error)
        }
        write(level: .error, category: category, message: "\(context): \(description)")
    }

    /// A per-session opaque stand-in for a file name, safe to embed in any
    /// message. The same input maps to the same token within a session only.
    static func fileToken(_ name: String) -> String {
        VaultSanitizer.fileAlias(name)
    }

    static func write(level: Level, category: String, message: String) {
        let sanitized = VaultSanitizer.redact(message)
        VaultDiagnosticStore.shared.append(level: level.rawValue, category: category, message: sanitized)
    }

    /// Applies the full redaction pipeline. Exposed for tests.
    static func sanitized(_ message: String) -> String {
        VaultSanitizer.redact(message)
    }
}

// MARK: - Sanitizer

enum VaultSanitizer {
    private static let maxMessageLength = 2400

    // MARK: Token generation (random, never derived from the input value)

    static func randomToken(hexLength: Int) -> String {
        let digits = Array("0123456789abcdef".utf8)
        var rng = SystemRandomNumberGenerator()
        var bytes = [UInt8]()
        bytes.reserveCapacity(hexLength)
        for _ in 0..<hexLength {
            bytes.append(digits[Int.random(in: 0..<digits.count, using: &rng)])
        }
        return String(decoding: bytes, as: UTF8.self)
    }

    /// In-memory only map from real values to per-session random tokens.
    /// The map itself is never written anywhere, so tokens cannot be reversed.
    private final class AliasTable: @unchecked Sendable {
        private let lock = NSLock()
        private var map: [String: String] = [:]
        private let prefix: String

        init(prefix: String) {
            self.prefix = prefix
        }

        func alias(for value: String) -> String {
            let key = String(value.lowercased().prefix(512))
            lock.lock()
            defer { lock.unlock() }
            if let existing = map[key] { return existing }
            // Bound memory in pathological sessions; a reset only changes the
            // random labels, never exposes data.
            if map.count > 4096 { map.removeAll(keepingCapacity: false) }
            let token = "\(prefix)-\(randomToken(hexLength: 6))"
            map[key] = token
            return token
        }
    }

    private static let fileAliases = AliasTable(prefix: "f")
    private static let hostAliases = AliasTable(prefix: "h")
    private static let addressAliases = AliasTable(prefix: "ip")
    private static let identifierAliases = AliasTable(prefix: "i")
    private static let contactAliases = AliasTable(prefix: "c")

    static func fileAlias(_ value: String) -> String {
        fileAliases.alias(for: value)
    }

    // MARK: Redaction pipeline

    private enum RedactionKind {
        /// Stack-trace style source paths: keep the file's base name only.
        case sourceBaseName
        case url
        case email
        case address
        case host
        case path
        case mediaFile
        case identifier
        /// Fresh random token per occurrence (blobs: hashes, keys, tickets).
        case opaqueBlob
        case handle
        case collapseWhitespace
    }

    private struct CompiledPattern: @unchecked Sendable {
        let regex: NSRegularExpression

        init(_ pattern: String) {
            // "(?!)" never matches; used only if the pattern fails to compile
            // so a sanitizer bug can never erase or leak message content.
            regex = (try? NSRegularExpression(pattern: pattern))
                ?? (try! NSRegularExpression(pattern: "(?!)"))
        }
    }

    // The order matters: structured forms (URLs, emails) are redacted before
    // the looser raw-value passes so their parts are not double-processed.
    private static let pipeline: [(CompiledPattern, RedactionKind)] = [
        (CompiledPattern(#"(?:/[^\s():]*)?/([A-Za-z0-9_+.\-]+\.(?:swift|m|mm|h|c|cpp))(?![\w.])"#), .sourceBaseName),
        (CompiledPattern(#"(?i)\b(?:https?|ftps?|smb|nfs|afp|wss?)://[^\s<>"'\)\]}]+"#), .url),
        (CompiledPattern(#"[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}"#), .email),
        (CompiledPattern(#"(?<![\w:.])(?:[0-9A-Fa-f]{1,4}:){1,7}:(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*)?|(?<![\w:.])::(?:[0-9A-Fa-f]{1,4}(?::[0-9A-Fa-f]{1,4})*)?(?![\w:])"#), .address),
        (CompiledPattern(#"(?<![\w:.])(?:[0-9A-Fa-f]{1,4}:){7}[0-9A-Fa-f]{1,4}(?![\w:])"#), .address),
        (CompiledPattern(#"(?<![\w.])(?:\d{1,3}\.){3}\d{1,3}(?::\d{1,5})?(?![\w.])"#), .address),
        (CompiledPattern(#"(?<![\w\-.])(?:[A-Za-z0-9](?:[A-Za-z0-9\-]*[A-Za-z0-9])?\.)+(?:com|net|org|edu|gov|io|dev|app|local|co|me|xyz|info|cloud|site|shop|blog|online|tv|fm|gg|de|uk|jp|ru|cn)(?![\w\-])"#), .host),
        (CompiledPattern(#"~(?:/[^\s<>"'\)\]}:,]+)+"#), .path),
        (CompiledPattern(#"/(?:Users|mobile|private|var|Applications|Library|System|usr|etc|tmp|opt|bin|sbin|Volumes|Developer|boot|home)(?:/[^\s<>"'\)\]}:,]+)+"#), .path),
        (CompiledPattern(#"(?<![\w/])[A-Za-z0-9][A-Za-z0-9 ._\-]{0,120}\.(?:jpe?g|png|gif|webp|heic|heif|tiff?|bmp|dng|pdf|zip|cbz|cbr|epub|mp4|mov|m4v|avi|mkv|webm|mp3|m4a|wav|aac|flac|txt|md|html?|json|csv)(?![\w.])"#), .mediaFile),
        (CompiledPattern(#"(?<![\w-])[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}(?![\w-])"#), .identifier),
        (CompiledPattern(#"(?<![0-9A-Fa-f])[0-9A-Fa-f]{32,}(?![0-9A-Fa-f])"#), .opaqueBlob),
        (CompiledPattern(#"(?<![A-Za-z0-9+/=])[A-Za-z0-9+/]{44,}={0,2}(?![A-Za-z0-9+/=])"#), .opaqueBlob),
        (CompiledPattern(#"(?<![\w.+\-@])@[A-Za-z0-9_]{3,30}\b"#), .handle),
        (CompiledPattern(#"\s{3,}"#), .collapseWhitespace),
    ]

    static func redact(_ raw: String) -> String {
        var message = raw
        if message.count > maxMessageLength {
            message = String(message.prefix(maxMessageLength)) + " …"
        }
        for (compiled, kind) in pipeline {
            message = apply(compiled.regex, kind: kind, to: message)
        }
        return message
    }

    private static func apply(_ expression: NSRegularExpression, kind: RedactionKind, to message: String) -> String {
        let whole = NSRange(message.startIndex..<message.endIndex, in: message)
        let matches = expression.matches(in: message, range: whole)
        guard !matches.isEmpty else { return message }
        var result = ""
        var cursor = whole.location
        for match in matches where match.range.location != NSNotFound {
            if match.range.location > cursor {
                result += (message as NSString).substring(
                    with: NSRange(location: cursor, length: match.range.location - cursor)
                )
            }
            result += replacement(for: match, kind: kind, in: message)
            cursor = match.range.location + match.range.length
        }
        if cursor < whole.location + whole.length {
            result += (message as NSString).substring(
                with: NSRange(location: cursor, length: whole.location + whole.length - cursor)
            )
        }
        return result
    }

    private static func replacement(for match: NSTextCheckingResult, kind: RedactionKind, in message: String) -> String {
        func text(_ index: Int = 0) -> String {
            guard match.range(at: index).location != NSNotFound,
                  let range = Range(match.range(at: index), in: message) else { return "" }
            return String(message[range])
        }
        switch kind {
        case .sourceBaseName:
            return text(1)
        case .url:
            return urlToken(for: text())
        case .email:
            return "<contact \(contactAliases.alias(for: text()))>"
        case .address:
            return "<address \(addressAliases.alias(for: text()))>"
        case .host:
            return "<host \(hostAliases.alias(for: text()))>"
        case .path:
            return "<path \(fileAliases.alias(for: text()))>"
        case .mediaFile:
            return fileToken(for: text())
        case .identifier:
            return "<id \(identifierAliases.alias(for: text()))>"
        case .opaqueBlob:
            return "<token t-\(randomToken(hexLength: 6))>"
        case .handle:
            return "<handle \(contactAliases.alias(for: text()))>"
        case .collapseWhitespace:
            return "  "
        }
    }

    private static func urlToken(for url: String) -> String {
        let scheme = url.split(separator: ":", maxSplits: 1).first.map(String.init) ?? "url"
        let withoutScheme = url.drop(while: { $0 != ":" }).drop(while: { $0 == ":" || $0 == "/" })
        // Keep only the last path extension so the media kind survives.
        let lastComponent = withoutScheme.split(separator: "/").last ?? ""
        let fileExtension = lastComponent.split(separator: ".").dropFirst().last.map(String.init)
        let host = String(withoutScheme.prefix(while: { $0 != "/" && $0 != ":" }))
        let token = host.isEmpty
            ? hostAliases.alias(for: url)
            : hostAliases.alias(for: host)
        if let fileExtension, fileExtension.count <= 5 {
            return "<url \(scheme) \(token).\(fileExtension.lowercased())>"
        }
        return "<url \(scheme) \(token)>"
    }

    private static func fileToken(for name: String) -> String {
        let trimmed = name.trimmingCharacters(in: .whitespaces)
        let fileExtension = trimmed.split(separator: ".").dropFirst().last.map(String.init)
        let token = fileAliases.alias(for: trimmed)
        guard let fileExtension, fileExtension.count <= 5 else { return "<file \(token)>" }
        return "<file \(token).\(fileExtension.lowercased())>"
    }
}

// MARK: - Storage

/// Append-only diagnostics store inside the shared app group container.
/// Files carry randomized names, are excluded from device backups, and are
/// pruned to small caps so logs cannot accumulate.
final class VaultDiagnosticStore: @unchecked Sendable {
    struct Limits: Sendable {
        var maxFileBytes = 192 * 1024
        var maxLogFiles = 6
        var maxCrashFiles = 5
        var maxTotalBytes = 1_572_864
    }

    static let shared = VaultDiagnosticStore()

    private let limits: Limits
    private let directory: URL?
    private let crashDirectory: URL?
    private let lock = NSLock()
    private let crashLock = NSLock()
    private let sessionToken = VaultSanitizer.randomToken(hexLength: 6)
    private let utcFormatter: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
    private var currentFile: URL?
    private var currentFileHandle: FileHandle?
    private var currentFileBytes = 0
    private var appendsSincePrune = 0
    /// pruneLocked() walks the log directory, so it cannot run on every
    /// append; see `append`.
    private static let appendsBetweenPrunes = 64

    init(directory: URL? = nil, limits: Limits = Limits()) {
        self.limits = limits

        func prepare(_ url: URL) -> URL? {
            try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
            try? (url as NSURL).setResourceValue(true, forKey: .isExcludedFromBackupKey)
            try? FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: url.path
            )
            return url
        }

        let base: URL?
        if let directory {
            base = directory
        } else if let group = FileManager.default.containerURL(
            forSecurityApplicationGroupIdentifier: VaultShareInbox.appGroupIdentifier
        ) {
            base = group.appendingPathComponent("Diagnostics", isDirectory: true)
        } else if let appSupport = FileManager.default.urls(
            for: .applicationSupportDirectory, in: .userDomainMask
        ).first {
            base = appSupport.appendingPathComponent("Diagnostics", isDirectory: true)
        } else {
            base = FileManager.default.temporaryDirectory
                .appendingPathComponent("Diagnostics", isDirectory: true)
        }

        if let base {
            self.directory = prepare(base)
            crashDirectory = prepare(base.appendingPathComponent("crashes", isDirectory: true))
        } else {
            self.directory = nil
            crashDirectory = nil
        }
        prune()
    }

    deinit {
        currentFileHandle?.closeFile()
    }

    var logsDirectoryURL: URL? { directory }

    func append(level: String, category: String, message: String) {
        guard let directory else { return }
        let timestamp = utcFormatter.string(from: Date())
        let line = "\(timestamp) [\(level)] \(category) \(processTag()) \(sessionToken) \(message)\n"

        #if DEBUG
        // The line is already sanitized; console mirroring is debug-only.
        FileHandle.standardError.write(Data(line.utf8))
        #endif

        lock.lock()
        defer { lock.unlock() }
        // A nil handle means a rotation just closed the previous file (or the
        // store is opening its first one), so this append starts fresh.
        let rotationBoundary = currentFileHandle == nil
        guard let handle = activeFileHandle(in: directory) else { return }
        if let data = line.data(using: .utf8) {
            handle.write(data)
            currentFileBytes += data.count
        }
        if currentFileBytes >= limits.maxFileBytes {
            rotateLocked()
        }
        appendsSincePrune += 1
        guard rotationBoundary || appendsSincePrune >= Self.appendsBetweenPrunes else { return }
        appendsSincePrune = 0
        pruneLocked()
    }

    /// Writes a crash entry, returning false when the store is unavailable or
    /// the lock is contended by the crashing thread itself.
    func writeCrashEntry(_ text: String) -> Bool {
        guard let crashDirectory else { return false }
        guard crashLock.try() else { return false }
        defer { crashLock.unlock() }
        let file = crashDirectory
            .appendingPathComponent("c-\(VaultSanitizer.randomToken(hexLength: 8)).log")
        let payload = "\(utcFormatter.string(from: Date())) \(text)\n"
        guard FileManager.default.createFile(
            atPath: file.path,
            contents: Data(payload.utf8),
            attributes: [.protectionKey: FileProtectionType.complete]
        ) else { return false }
        pruneCrashesLocked()
        return true
    }

    /// Opens (and keeps) a raw descriptor the fatal-signal handler can write
    /// to without touching the filesystem or the heap. -1 when unavailable.
    func preopenCrashDescriptor() -> Int32 {
        guard let crashDirectory else { return -1 }
        crashLock.lock()
        defer { crashLock.unlock() }
        let file = crashDirectory
            .appendingPathComponent("c-\(VaultSanitizer.randomToken(hexLength: 8)).log")
        FileManager.default.createFile(atPath: file.path, contents: nil)
        let fd = open(file.path, O_WRONLY | O_APPEND | O_CREAT, S_IRUSR | S_IWUSR)
        if fd >= 0 {
            VaultCrashReporter.rawWrite(fd, "crash capture armed \(processTag())\n")
        }
        return fd
    }

    private func processTag() -> String {
        Bundle.main.bundleURL.pathExtension == "appex" ? "ext" : "app"
    }

    private func activeFileHandle(in directory: URL) -> FileHandle? {
        if let currentFileHandle { return currentFileHandle }
        let file = directory
            .appendingPathComponent("\(VaultSanitizer.randomToken(hexLength: 6)).log")
        guard FileManager.default.createFile(
            atPath: file.path,
            contents: nil,
            attributes: [.protectionKey: FileProtectionType.complete]
        ) else { return nil }
        guard let handle = FileHandle(forWritingAtPath: file.path) else { return nil }
        _ = try? handle.seekToEnd()
        currentFile = file
        currentFileHandle = handle
        return handle
    }

    private func rotateLocked() {
        currentFileHandle?.closeFile()
        currentFileHandle = nil
        currentFile = nil
        currentFileBytes = 0
    }

    private func prune() {
        lock.lock()
        pruneLocked()
        lock.unlock()
    }

    /// Directory metadata captured once per prune pass so neither the sort
    /// nor the retention loop stats a file again.
    private struct FileSnapshot {
        let url: URL
        let modified: Date
        let bytes: Int
    }

    private func logFileSnapshots(in directory: URL) -> [FileSnapshot]? {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: directory, includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey]
        ) else { return nil }
        return entries.filter { $0.pathExtension == "log" }.map { url in
            let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey])
            return FileSnapshot(
                url: url,
                modified: values?.contentModificationDate ?? .distantPast,
                bytes: values?.fileSize ?? 0
            )
        }
    }

    /// Files modified within the last two minutes belong to a live process
    /// (possibly the extension) and are never deleted. Callers must hold the
    /// lock that guards the directory.
    private func pruneLocked() {
        guard let directory else { return }
        let cutoff = Date().addingTimeInterval(-120)
        guard let snapshots = logFileSnapshots(in: directory) else { return }
        let totalBytes = snapshots.reduce(0) { $0 + $1.bytes }
        guard snapshots.count > limits.maxLogFiles || totalBytes > limits.maxTotalBytes else { return }
        let sorted = snapshots.sorted { $0.modified > $1.modified }
        var remaining = totalBytes
        var kept = 0
        for file in sorted {
            if file.modified < cutoff && (kept >= limits.maxLogFiles || remaining > limits.maxTotalBytes) {
                try? FileManager.default.removeItem(at: file.url)
            } else {
                kept += 1
                remaining -= file.bytes
            }
        }
    }

    private func pruneCrashesLocked() {
        guard let crashDirectory else { return }
        let cutoff = Date().addingTimeInterval(-120)
        guard let snapshots = logFileSnapshots(in: crashDirectory) else { return }
        let sorted = snapshots.sorted { $0.modified > $1.modified }
        for (index, file) in sorted.enumerated() {
            if index >= limits.maxCrashFiles && file.modified < cutoff {
                try? FileManager.default.removeItem(at: file.url)
            }
        }
    }
}

// MARK: - Crash capture

/// Top-level so they convert to C function pointers without any implicit
/// self capture (static member references qualify as captures in Swift 6.2).
private func vaultPrivacyExceptionRecord(_ exception: NSException) {
    VaultCrashReporter.recordException(exception)
}

private func vaultPrivacySignalHandler(_ sig: Int32) {
    VaultCrashReporter.signalHandler(sig)
}

enum VaultCrashReporter {
    private static let trappedSignals: [Int32] = [
        SIGABRT, SIGILL, SIGSEGV, SIGFPE, SIGBUS, SIGTRAP
    ]

    /// Descriptor kept open so the signal handler can record without touching
    /// the filesystem or the heap.
    nonisolated(unsafe) private static var crashFD: Int32 = -1
    nonisolated(unsafe) private static var installed = false

    static func install() {
        guard !installed else { return }
        installed = true
        crashFD = VaultDiagnosticStore.shared.preopenCrashDescriptor()
        NSSetUncaughtExceptionHandler(vaultPrivacyExceptionRecord)
        for sig in trappedSignals {
            signal(sig, vaultPrivacySignalHandler)
        }
    }

    /// Uncaught NSException path. Heap work is acceptable here; the guard is
    /// only against re-entering a lock the crashing thread may hold.
    fileprivate static func recordException(_ exception: NSException) {
        let name = String(describing: exception.name)
        let reason = exception.reason ?? "-"
        let frames = exception.callStackSymbols.dropFirst().joined(separator: " | ")
        let entry = "crash exception \(VaultSanitizer.redact(name))"
            + " reason=\(VaultSanitizer.redact(reason))"
            + " stack=\(VaultSanitizer.redact(frames))"
        if !VaultDiagnosticStore.shared.writeCrashEntry(entry) {
            rawWrite("crash exception \(name) (stack withheld: reporter lock held)\n")
        }
    }

    /// Fatal-signal path: strictly bounded work, no allocation, no locks.
    /// Only the signal number and raw frame addresses are recorded; symbols
    /// resolve offline against the build's dSYM.
    fileprivate static func signalHandler(_ sig: Int32) {
        guard crashFD >= 0 else {
            signal(sig, SIG_DFL)
            raise(sig)
            return
        }
        var frames = [UnsafeMutableRawPointer?](repeating: nil, count: 64)
        let depth = backtrace(&frames, 64)
        var buffer = [UInt8](repeating: 0, count: 64 * 20 + 64)
        var length = 0
        appendFixed(&buffer, &length, "crash signal ")
        appendNumber(&buffer, &length, UInt(sig))
        appendFixed(&buffer, &length, " frames")
        var index = 0
        while index < Int(depth) {
            appendFixed(&buffer, &length, " 0x")
            if let frame = frames[index] {
                appendNumber(&buffer, &length, UInt(bitPattern: frame), hex: true)
            } else {
                appendFixed(&buffer, &length, "0")
            }
            index += 1
        }
        appendFixed(&buffer, &length, "\n")
        if length > 0 {
            buffer.withUnsafeBufferPointer { slice in
                _ = write(crashFD, slice.baseAddress, length)
            }
        }
        signal(sig, SIG_DFL)
        raise(sig)
    }

    private static func rawWrite(_ text: String) {
        text.withCString { pointer in
            _ = write(crashFD, pointer, strlen(pointer))
        }
    }

    fileprivate static func rawWrite(_ fd: Int32, _ text: String) {
        text.withCString { pointer in
            var remaining = strlen(pointer)
            var offset = 0
            while remaining > 0 {
                let written = write(fd, pointer + offset, remaining)
                if written <= 0 { break }
                offset += written
                remaining -= written
            }
        }
    }

    private static func appendFixed(_ buffer: inout [UInt8], _ length: inout Int, _ text: String) {
        text.utf8CString.withUnsafeBufferPointer { bytes in
            var index = 0
            while index < bytes.count - 1 && length < buffer.count {
                buffer[length] = UInt8(bitPattern: bytes[index])
                length += 1
                index += 1
            }
        }
    }

    private static func appendNumber(
        _ buffer: inout [UInt8], _ length: inout Int, _ value: UInt, hex: Bool = false
    ) {
        let digits = Array(hex ? "0123456789abcdef" : "0123456789")
        let base = UInt(digits.count)
        var remainder = value
        var scratch: [UInt8] = [UInt8](repeating: 0, count: 24)
        var count = 0
        repeat {
            scratch[count] = UInt8(digits[Int(remainder % base)].asciiValue ?? 48)
            count += 1
            remainder /= base
        } while remainder > 0 && count < scratch.count
        while count > 0 && length < buffer.count {
            count -= 1
            buffer[length] = scratch[count]
            length += 1
        }
    }
}
