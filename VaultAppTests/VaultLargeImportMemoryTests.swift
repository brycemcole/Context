import CryptoKit
import XCTest
@testable import VaultApp

/// Guards the import pipeline against whole-file memory loads. A multi-GB
/// import must stream through the crypto and thumbnail stages at a bounded
/// resident footprint, or iOS jetsam kills the app exactly like the reported
/// 2 GB import crash.
final class VaultLargeImportMemoryTests: XCTestCase {
    private let twoGigabytes: UInt64 = 2 * 1024 * 1024 * 1024
    /// The pipeline should hold a few chunk buffers (~4 MB each). The budget
    /// leaves room for AVFoundation's still-frame generator and ImageIO while
    /// still failing loudly if any stage loads the whole file.
    private let footprintBudget: UInt64 = 512 * 1024 * 1024

    func testTwoGigabyteFileImportStreamsAtBoundedFootprint() async throws {
        let root = try temporaryDirectory(named: "LargeImportMemory")
        defer { try? FileManager.default.removeItem(at: root) }
        let manifest = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1

        let source = root.appendingPathComponent("two-gigabytes.mov")
        try makeSparseFile(at: source, size: twoGigabytes)
        defer { try? FileManager.default.removeItem(at: source) }

        let footprintBefore = currentFootprintBytes()
        let updated = try VaultStore.importFile(
            at: source,
            folderURL: root,
            key: key,
            currentManifest: manifest,
            originalName: "two-gigabytes.mov",
            sourceApplication: "Files",
            contentType: .quickTimeMovie
        )
        let footprintAfterImport = currentFootprintBytes()
        let importGrowth = footprintAfterImport - footprintBefore

        let entry = try XCTUnwrap(updated.entries.first { $0.originalName == "two-gigabytes.mov" })
        XCTAssertEqual(entry.plainByteCount, Int64(twoGigabytes))

        let destination = root.appendingPathComponent("decrypted-check.mov")
        try VaultCrypto.decryptFile(
            at: storedBlobURL(for: entry, in: root),
            to: destination,
            key: key,
            purpose: "blob:\(entry.id.uuidString)"
        )
        let footprintAfterDecrypt = currentFootprintBytes()
        let decryptGrowth = footprintAfterDecrypt - footprintAfterImport

        let values = try destination.resourceValues(forKeys: [.fileSizeKey])
        XCTAssertEqual(Int64(values.fileSize ?? 0), Int64(twoGigabytes))

        print("Large-import footprint: import +\(ByteCountFormatter.string(fromByteCount: Int64(importGrowth), countStyle: .memory)), decrypt +\(ByteCountFormatter.string(fromByteCount: Int64(decryptGrowth), countStyle: .memory))")

        XCTAssertLessThan(importGrowth, footprintBudget, "Importing a 2 GB file grew the memory footprint; a stage is loading the file into memory.")
        XCTAssertLessThan(decryptGrowth, footprintBudget, "Decrypting a 2 GB blob grew the memory footprint; decryption is not streaming.")
    }

    // MARK: - Helpers

    private func makeSparseFile(at url: URL, size: UInt64) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: size)
    }

    private func storedBlobURL(for entry: VaultEntry, in root: URL) -> URL {
        root.appendingPathComponent("objects").appendingPathComponent(entry.blobName)
    }

    private func temporaryDirectory(named name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func currentFootprintBytes() -> UInt64 {
        var info = task_vm_info_data_t()
        var count = mach_msg_type_number_t(MemoryLayout<task_vm_info_data_t>.stride / MemoryLayout<integer_t>.stride)
        let result = withUnsafeMutablePointer(to: &info) { pointer in
            pointer.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                task_info(mach_task_self_, task_flavor_t(TASK_VM_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return info.phys_footprint
    }
}
