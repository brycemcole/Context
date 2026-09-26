import CryptoKit
import XCTest
@testable import VaultApp

/// Distinguishes why FileHandle.read(upToCount:) charged the whole 2 GB file
/// to the process footprint: chunk lifetime (autorelease) vs. the read
/// mechanism itself. Whichever variant stays flat is the streaming primitive
/// the import pipeline should use.
final class VaultReadStrategyFootprintTests: XCTestCase {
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

    func testFileHandleReadInsidePerChunkAutoreleasePool() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pool-\(UUID().uuidString).bin")
        try makeSparseFile(at: url, size: twoGigabytes)
        defer { try? FileManager.default.removeItem(at: url) }

        let before = currentFootprintBytes()
        let handle = try FileHandle(forReadingFrom: url)
        var hasher = SHA256()
        while true {
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: chunkSize)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        try handle.close()
        let growth = currentFootprintBytes() - before
        print("BISECT autoreleasepool-per-chunk growth: \(growth)")
        print("BISECT digest: \(hasher.finalize().description.prefix(8))")
    }

    func testPosixReadIntoReusedBuffer() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("posix-\(UUID().uuidString).bin")
        try makeSparseFile(at: url, size: twoGigabytes)
        defer { try? FileManager.default.removeItem(at: url) }

        let before = currentFootprintBytes()
        let fd = open(url.path, O_RDONLY)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: chunkSize, alignment: MemoryLayout<UInt8>.alignment)
        defer { buffer.deallocate() }
        var hasher = SHA256()
        while true {
            let bytesRead = read(fd, buffer, chunkSize)
            if bytesRead <= 0 { break }
            hasher.update(bufferPointer: UnsafeRawBufferPointer(start: buffer, count: bytesRead))
        }
        let growth = currentFootprintBytes() - before
        print("BISECT posix-read growth: \(growth)")
        print("BISECT digest: \(hasher.finalize().description.prefix(8))")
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
