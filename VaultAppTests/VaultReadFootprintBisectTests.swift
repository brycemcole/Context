import CryptoKit
import XCTest
@testable import VaultApp

/// Bisects where the 2 GB import's footprint growth comes from: plain
/// FileHandle chunked reads, hashing, encryption, and file writes, measured
/// in isolation.
final class VaultReadFootprintBisectTests: XCTestCase {
    private let twoGigabytes: UInt64 = 2 * 1024 * 1024 * 1024
    private let chunkSize = 4 * 1024 * 1024

    func makeSparseFile(at url: URL, size: UInt64) throws {
        guard FileManager.default.createFile(atPath: url.path, contents: nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        try handle.truncate(atOffset: size)
    }

    func testFileHandleChunkedReadFootprint() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("bisect-\(UUID().uuidString).bin")
        try makeSparseFile(at: url, size: twoGigabytes)
        defer { try? FileManager.default.removeItem(at: url) }

        let before = currentFootprintBytes()
        let handle = try FileHandle(forReadingFrom: url)
        var hasher = SHA256()
        while let chunk = try handle.read(upToCount: chunkSize), !chunk.isEmpty {
            hasher.update(data: chunk)
        }
        try handle.close()
        let growth = currentFootprintBytes() - before
        print("BISECT chunked-read+hash footprint growth: \(growth)")
        print("BISECT digest prefix: \(hasher.finalize().description.prefix(8))")
    }

    func testHashOnlyFootprint() throws {
        let chunk = Data(count: chunkSize)
        let before = currentFootprintBytes()
        var hasher = SHA256()
        for _ in 0..<(twoGigabytes / UInt64(chunkSize)) {
            hasher.update(data: chunk)
        }
        let growth = currentFootprintBytes() - before
        print("BISECT hash-only footprint growth: \(growth)")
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
