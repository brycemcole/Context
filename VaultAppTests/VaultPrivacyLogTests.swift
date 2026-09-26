import XCTest
@testable import VaultApp

final class VaultPrivacyLogTests: XCTestCase {
    // MARK: Sanitizer

    func testRedactsEveryIdentifiableShape() {
        let uuid = "0F4A2C1E-93B7-42D5-8A61-C0FFEE123456"
        let hash = String(repeating: "a1b2c3d4", count: 8)
        let message = [
            "connect failed for https://api.example.com/v1/media/cover.jpg?token=zZ9",
            "from 192.168.1.7:445 and [fe80::1]",
            "share nas.local user alice@example.com handle @alice_99",
            "path /Users/jappleseed/Library/Containers/vault/tmp and ~/secrets/notes.txt",
            "item beach day 2026.jpg id \(uuid) digest \(hash)",
        ].joined(separator: " | ")

        let result = VaultPrivacyLog.sanitized(message)

        XCTAssertFalse(result.contains("api.example.com"))
        XCTAssertFalse(result.contains("192.168.1.7"))
        XCTAssertFalse(result.contains("fe80::1"))
        XCTAssertFalse(result.contains("nas.local"))
        XCTAssertFalse(result.contains("alice@example.com"))
        XCTAssertFalse(result.contains("@alice_99"))
        XCTAssertFalse(result.contains("jappleseed"))
        XCTAssertFalse(result.contains("secrets"))
        XCTAssertFalse(result.contains("beach day"))
        XCTAssertFalse(result.contains(uuid))
        XCTAssertFalse(result.contains(hash))

        // Error-relevant shape survives: scheme, media kind, and structure.
        XCTAssertTrue(result.contains("<url https"))
        XCTAssertTrue(result.contains(".jpg>"))
        XCTAssertTrue(result.contains("<address ip-"))
        XCTAssertTrue(result.contains("<host h-"))
        XCTAssertTrue(result.contains("<contact c-"))
        XCTAssertTrue(result.contains("<handle c-"))
        XCTAssertTrue(result.contains("<path f-"))
        XCTAssertTrue(result.contains("<file f-"))
        XCTAssertTrue(result.contains("<id i-"))
        XCTAssertTrue(result.contains("<token t-"))
    }

    func testFileNameTokensAreStableWithinSessionButOpaque() {
        let first = VaultPrivacyLog.fileToken("IMG_4032.HEIC")
        let second = VaultPrivacyLog.fileToken("img_4032.heic")
        let other = VaultPrivacyLog.fileToken("IMG_0007.HEIC")

        XCTAssertEqual(first, second, "same name must map to one token per session")
        XCTAssertNotEqual(first, other)
        XCTAssertTrue(first.hasPrefix("f-"))
        XCTAssertEqual(first.dropFirst(2).count, 6)
        XCTAssertTrue(first.dropFirst(2).allSatisfy { $0.isHexDigit })
        XCTAssertFalse(first.lowercased().contains("4032"))
    }

    func testStackTracesKeepOnlySourceBaseName() {
        let frame = "3  VaultApp  0x0000000102a4e1f0"
            + " + 1234 (in VaultApp)"
            + " (/Users/jappleseed/Context/VaultApp/Services/VaultStore.swift:419)"
        let result = VaultPrivacyLog.sanitized(frame)

        XCTAssertTrue(result.contains("VaultStore.swift:419"))
        XCTAssertFalse(result.contains("jappleseed"))
        XCTAssertFalse(result.contains("/Users/"))
    }

    func testTimestampsErrorCodesAndCountsSurvive() {
        let message = "2026-09-10T18:34:56.123Z [error] HTTP 500 after 3 attempts, 4096 bytes left"
        XCTAssertEqual(VaultPrivacyLog.sanitized(message), message)
    }

    // MARK: Store

    private func makeStore(name: String,
                           limits: VaultDiagnosticStore.Limits) -> (VaultDiagnosticStore, URL) {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("privacy-log-tests-\(name)-\(UUID().uuidString)")
        let store = VaultDiagnosticStore(directory: root, limits: limits)
        return (store, root)
    }

    func testLogFileNamesAreRandomized() throws {
        let (store, root) = makeStore(name: "names", limits: .init())
        defer { try? FileManager.default.removeItem(at: root) }

        store.append(level: "event", category: "test", message: "entry one")
        let logs = try FileManager.default.contentsOfDirectory(atPath: root.path)
            .filter { $0.hasSuffix(".log") }
        XCTAssertEqual(logs.count, 1)
        let name = logs[0].replacingOccurrences(of: ".log", with: "")
        XCTAssertEqual(name.count, 6)
        XCTAssertTrue(name.allSatisfy { $0.isHexDigit })
        XCTAssertFalse(name.contains("2026"))
    }

    func testRotationAndPruningBoundFileCount() throws {
        var limits = VaultDiagnosticStore.Limits()
        limits.maxFileBytes = 512
        limits.maxLogFiles = 2
        limits.maxTotalBytes = 10_485_760
        let (store, root) = makeStore(name: "rotate", limits: limits)
        defer { try? FileManager.default.removeItem(at: root) }

        let line = String(repeating: "x", count: 160)
        for _ in 0..<12 {
            store.append(level: "warning", category: "test", message: line)
        }

        // Age every file past the live-process grace window, then force a
        // prune by appending again.
        let cutoff = Date().addingTimeInterval(-180)
        let logsURL = try XCTUnwrap(store.logsDirectoryURL)
        for item in try FileManager.default.contentsOfDirectory(
            at: logsURL, includingPropertiesForKeys: nil
        ) where item.pathExtension == "log" {
            try FileManager.default.setAttributes(
                [.modificationDate: cutoff], ofItemAtPath: item.path
            )
        }
        store.append(level: "event", category: "test", message: "trigger prune")

        let remaining = try FileManager.default.contentsOfDirectory(atPath: logsURL.path)
            .filter { $0.hasSuffix(".log") }
        XCTAssertLessThanOrEqual(remaining.count, limits.maxLogFiles)
    }

    func testCrashEntryWriteIsRandomizedAndContained() throws {
        let (store, root) = makeStore(name: "crash", limits: .init())
        defer { try? FileManager.default.removeItem(at: root) }

        let written = store.writeCrashEntry(
            "crash exception TestCrash reason=synthetic stack=0x1 0x2"
        )
        XCTAssertTrue(written)

        let crashes = try FileManager.default.contentsOfDirectory(atPath: root.appendingPathComponent("crashes").path)
        XCTAssertEqual(crashes.count, 1)
        XCTAssertTrue(crashes[0].hasPrefix("c-"))
        XCTAssertTrue(crashes[0].hasSuffix(".log"))
        XCTAssertEqual(crashes[0].dropFirst(2).dropLast(4).count, 8)

        let payload = try String(
            contentsOf: root.appendingPathComponent("crashes").appendingPathComponent(crashes[0]),
            encoding: .utf8
        )
        XCTAssertTrue(payload.contains("TestCrash"))
        XCTAssertTrue(payload.contains("synthetic"))
    }

    func testRedactionIsAppliedBeforePersistence() throws {
        let (store, root) = makeStore(name: "persist", limits: .init())
        defer { try? FileManager.default.removeItem(at: root) }

        let sanitized = VaultPrivacyLog.sanitized("leak attempt /Users/jappleseed/secret.mp4")
        XCTAssertFalse(sanitized.contains("jappleseed"))
        // Absolute paths are redacted by the path pass, which runs before the
        // bare-filename pass.
        XCTAssertTrue(sanitized.contains("<path f-"))

        // Local store round-trip keeps the sanitized payload readable.
        store.append(level: "error", category: "test", message: sanitized)
        let logsURL = try XCTUnwrap(store.logsDirectoryURL)
        let fileURL = try XCTUnwrap(try FileManager.default.contentsOfDirectory(
            at: logsURL, includingPropertiesForKeys: nil
        ).first(where: { $0.pathExtension == "log" }))
        let contents = try String(contentsOf: fileURL, encoding: .utf8)
        XCTAssertTrue(contents.contains("[error] test"))
        XCTAssertTrue(contents.contains("<path f-"))
    }
}
