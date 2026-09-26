import CryptoKit
import Foundation

/// Portable, passphrase-protected backups of the whole vault.
///
/// Until now iCloud was the only way content left the device, which means a
/// lost phone plus a lost iCloud account is a total loss. A backup archive is
/// a single `.contextbackup` file that can live anywhere — another Mac, an
/// external drive, another cloud — while staying encrypted with a passphrase
/// the user chooses independently of their storage PIN.
///
/// Format version 2 (all integers big-endian), written by every export:
///   magic "CTXBK2" | u32 header length | header JSON | records…
/// The header carries the KDF parameters, the sealed archived manifest, and
/// the ordered list of record descriptors. The manifest holds OCR text,
/// notes, filenames, and source URLs — the same reason the on-device
/// manifest is encrypted at rest — so it is sealed under the archive key
/// like every other payload; only the record layout and counts are
/// readable without the passphrase. Each record is
///   u64 body length | body
/// where the body is a sequence of frames
///   u32 frame length | sealed frame
/// and each sealed frame is `VaultCrypto.encrypt` of at most 4 MiB of
/// plaintext under the passphrase-derived archive key (its own nonce and
/// subkey salt per frame). Records stream through `FileHandle`, so peak
/// memory is one chunk buffer plus one thumbnail regardless of vault size,
/// and the vault's master key never leaves the device.
///
/// Format version 1 ("CTXBK1") stays readable: magic | u16 header length |
/// header JSON | one sealed `ArchiveContents` JSON (every blob base64 inside
/// the payload). Only `decodeArchive` still understands it.
enum VaultBackupService {
    static let fileExtension = "contextbackup"
    private static let legacyMagic = Data("CTXBK1".utf8)
    private static let currentMagic = Data("CTXBK2".utf8)
    private static let currentFormatVersion = 2
    private static let purpose = "context-backup"
    /// Plaintext bound per sealed frame; matches VaultCrypto's streaming
    /// chunk size so per-record memory stays at one buffer plus overhead.
    private static let plaintextChunkSize = 4 * 1024 * 1024
    /// `VaultCrypto.encrypt` adds ~50 envelope bytes per frame; the slack
    /// only exists so a corrupt length prefix is rejected before a huge read.
    private static let maxSealedFrameLength = plaintextChunkSize + 512
    /// Display derivatives are small; a larger "thumbnail" record means the
    /// file is damaged, not that a thumbnail grew.
    private static let maxThumbnailRecordLength = 64 * 1024 * 1024
    /// Bound on the declared header size so a corrupt length field cannot
    /// trigger a multi-gigabyte read before any content is validated.
    private static let maxHeaderLength = 256 * 1024 * 1024

    struct Header: Codable, Sendable {
        var version: Int
        var createdAt: Date
        var entryCount: Int
        var kdf: KDFConfig
        /// Version 2 only. The archived manifest, sealed under the archive
        /// key; nil in version-one archives, whose manifest lives inside the
        /// sealed payload.
        var sealedManifest: Data? = nil
        /// Version 2 only. One descriptor per record, in file order.
        var records: [RecordDescriptor]? = nil
    }

    /// Identifies one record's payload. `key` doubles as the reconstruction
    /// key: the `blobName` an object record restores under, or the entry
    /// UUID string a thumbnail record is looked up by — the same keys
    /// `ArchiveContents.objects` and `.thumbnails` are keyed by.
    struct RecordDescriptor: Codable, Sendable {
        enum Kind: String, Codable, Sendable {
            case object
            case thumbnail
        }

        var kind: Kind
        var key: String
    }

    struct ArchiveContents: Codable, Sendable {
        var manifest: VaultManifest
        /// Blob name to plaintext bytes, base64 encoded by `JSONEncoder`.
        var objects: [String: Data]
        /// Entry ID to decrypted display derivative. Optional keeps version-one
        /// archives made before thumbnail preservation fully readable.
        var thumbnails: [String: Data]? = nil
    }

    struct Progress: Sendable {
        var completed: Int
        var total: Int
    }

    enum BackupError: LocalizedError {
        case invalidArchive
        case unsupportedVersion
        case wrongPassphrase
        case weakPassphrase
        case unreadableEntry(String)
        case incompleteArchive

        var errorDescription: String? {
            switch self {
            case .invalidArchive: "This file is not a Context backup."
            case .unsupportedVersion: "This backup was made by a newer version of Context."
            case .wrongPassphrase: "That passphrase does not unlock this backup, or the file is damaged."
            case .weakPassphrase: "Use a backup passphrase of at least 12 characters."
            case .unreadableEntry(let name): "Could not read \(name). The backup was not created."
            case .incompleteArchive: "This Context backup is incomplete or damaged."
            }
        }
    }

    /// Where an entry's plaintext lives while its record is being written.
    /// Streaming blobs decrypt to a temp file so a multi-GB object never
    /// becomes fully resident; small sealed blobs decrypt in memory.
    private enum PlaintextSource {
        case data(Data)
        case file(URL)
    }

    private static let encoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    private static let decoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    /// Writes an encrypted archive of every active entry to `destination`.
    static func exportArchive(
        manifest: VaultManifest,
        folderURL: URL,
        key: SymmetricKey,
        passphrase: String,
        to destination: URL,
        progress: (@Sendable (Progress) -> Void)? = nil,
        isCancelled: (@Sendable () -> Bool)? = nil
    ) throws {
        guard passphrase.count >= 12 else { throw BackupError.weakPassphrase }

        // The manifest is deterministic from the input, so the header can be
        // written before any content is read. An entry that turns out
        // unreadable aborts the export and removes the temp file, so the
        // destination only ever appears once the backup is complete — a
        // successful backup must be a complete recovery point.
        let entries = manifest.entries.filter { $0.deletedAt == nil && !$0.ephemeralDuplicate }
        var archivedManifest = manifest
        archivedManifest.entries = entries
        let exportedEntryIDs = Set(entries.map(\.id))
        archivedManifest.folders = archivedManifest.folders?.map { folder in
            var archived = folder
            if archived.coverEntryID.map(exportedEntryIDs.contains) == false {
                archived.coverEntryID = nil
            }
            return archived
        }
        var records: [RecordDescriptor] = []
        records.reserveCapacity(entries.count * 2)
        for entry in entries {
            records.append(RecordDescriptor(kind: .object, key: entry.blobName))
            if entry.thumbnailBlobName != nil {
                records.append(RecordDescriptor(kind: .thumbnail, key: entry.id.uuidString))
            }
        }
        try validateManifestStructure(archivedManifest, expectedEntryCount: entries.count)

        let kdf = try VaultCrypto.makeKDFConfig()
        let archiveKey = try VaultCrypto.deriveKey(passphrase: passphrase, kdf: kdf)
        let sealedManifest: Data
        do {
            sealedManifest = try VaultCrypto.encrypt(
                try encoder.encode(archivedManifest),
                key: archiveKey,
                purpose: purpose
            )
        } catch {
            throw BackupError.invalidArchive
        }
        let header = Header(
            version: currentFormatVersion,
            createdAt: Date(),
            entryCount: entries.count,
            kdf: kdf,
            sealedManifest: sealedManifest,
            records: records
        )
        let headerData = try encoder.encode(header)
        guard headerData.count <= Int(UInt32.max) else { throw BackupError.invalidArchive }

        // All bytes go to a sibling temp file first; the destination is only
        // replaced on success, exactly like the old single-shot write.
        let temporaryURL = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(destination.lastPathComponent).partial-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: temporaryURL.path, contents: nil)
        let workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultBackupExport", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        do {
            try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: workDirectory) }
            let output = try FileHandle(forWritingTo: temporaryURL)
            do {
                try output.write(contentsOf: currentMagic)
                try output.write(contentsOf: beBytes(UInt32(headerData.count)))
                try output.write(contentsOf: headerData)

                for (offset, entry) in entries.enumerated() {
                    if isCancelled?() == true || Task.isCancelled { throw CancellationError() }
                    progress?(Progress(completed: offset, total: entries.count))
                    try writeObjectRecord(
                        for: entry,
                        folderURL: folderURL,
                        key: key,
                        archiveKey: archiveKey,
                        workDirectory: workDirectory,
                        output: output
                    )
                    if entry.thumbnailBlobName != nil {
                        try writeThumbnailRecord(
                            for: entry,
                            folderURL: folderURL,
                            key: key,
                            archiveKey: archiveKey,
                            output: output
                        )
                    }
                }
                progress?(Progress(completed: entries.count, total: entries.count))
                if isCancelled?() == true || Task.isCancelled { throw CancellationError() }

                try output.synchronize()
                try output.close()
            } catch {
                try? output.close()
                try? FileManager.default.removeItem(at: temporaryURL)
                throw error
            }
            try FileManager.default.setAttributes(
                [.protectionKey: FileProtectionType.complete],
                ofItemAtPath: temporaryURL.path
            )
            if FileManager.default.fileExists(atPath: destination.path) {
                _ = try FileManager.default.replaceItemAt(destination, withItemAt: temporaryURL)
            } else {
                try FileManager.default.moveItem(at: temporaryURL, to: destination)
            }
        } catch {
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    /// Decrypts one entry with the vault key and appends it re-encrypted
    /// under the archive key, preserving the old format's security property:
    /// the backup is unreadable without the passphrase, manifest included.
    private static func writeObjectRecord(
        for entry: VaultEntry,
        folderURL: URL,
        key: SymmetricKey,
        archiveKey: SymmetricKey,
        workDirectory: URL,
        output: FileHandle
    ) throws {
        let plaintext: PlaintextSource
        do {
            // `VaultCrypto.decryptFile` reads the blob itself, so the whole
            // decrypt has to happen inside the security scope.
            let decryptedFileURL = try VaultFileAccess.withAccess(to: folderURL) { root -> URL? in
                let blobURL = VaultStore.blobFileURL(for: entry, folderURL: root)
                guard VaultCrypto.isStreamingBlob(at: blobURL) else { return nil }
                let destination = workDirectory.appendingPathComponent("\(entry.id.uuidString).plaintext")
                try VaultCrypto.decryptFile(
                    at: blobURL,
                    to: destination,
                    key: key,
                    purpose: "blob:\(entry.id.uuidString)"
                )
                return destination
            }
            if let decryptedFileURL {
                plaintext = .file(decryptedFileURL)
            } else {
                plaintext = .data(try VaultStore.decryptEntry(entry, folderURL: folderURL, key: key))
            }
        } catch let error as BackupError {
            throw error
        } catch {
            // Never hide an unreadable object by silently producing a
            // partial backup.
            throw BackupError.unreadableEntry(entry.originalName)
        }
        defer {
            if case .file(let url) = plaintext {
                try? FileManager.default.removeItem(at: url)
            }
        }
        try writeRecord(plaintext: plaintext, archiveKey: archiveKey, output: output)
    }

    private static func writeThumbnailRecord(
        for entry: VaultEntry,
        folderURL: URL,
        key: SymmetricKey,
        archiveKey: SymmetricKey,
        output: FileHandle
    ) throws {
        let data: Data
        do {
            guard let thumbnailURL = try VaultStore.decryptedThumbnailURL(
                for: entry,
                folderURL: folderURL,
                key: key
            ) else {
                throw BackupError.unreadableEntry(entry.originalName)
            }
            data = try Data(contentsOf: thumbnailURL)
        } catch let error as BackupError {
            throw error
        } catch {
            throw BackupError.unreadableEntry(entry.originalName)
        }
        try writeRecord(plaintext: .data(data), archiveKey: archiveKey, output: output)
    }

    /// Appends one record: a placeholder body length, the sealed frames, then
    /// a seek back to patch the length now that the frame count is known.
    private static func writeRecord(
        plaintext: PlaintextSource,
        archiveKey: SymmetricKey,
        output: FileHandle
    ) throws {
        let lengthFieldOffset = output.offsetInFile
        try output.write(contentsOf: beBytes(UInt64(0)))
        var bodyLength = UInt64(0)
        // Sealing each frame independently gives every record its own GCM
        // nonces; the per-frame subkey salt comes from `VaultCrypto.encrypt`.
        func emitFrame(_ chunk: Data) throws {
            let sealed = try VaultCrypto.encrypt(chunk, key: archiveKey, purpose: purpose)
            try output.write(contentsOf: beBytes(UInt32(sealed.count)))
            try output.write(contentsOf: sealed)
            bodyLength += UInt64(sealed.count) + 4
        }
        switch plaintext {
        case .data(let data):
            for start in stride(from: 0, to: data.count, by: plaintextChunkSize) {
                let end = min(start + plaintextChunkSize, data.count)
                try autoreleasepool { try emitFrame(data.subdata(in: start..<end)) }
            }
            if data.isEmpty { try emitFrame(Data()) }
        case .file(let url):
            let input = try FileHandle(forReadingFrom: url)
            defer { try? input.close() }
            var wroteAnyChunk = false
            while true {
                // See VaultCrypto.encryptFile: FileHandle.read hands back
                // autoreleased Data, so a bare loop pins every chunk until
                // the enclosing pool drains.
                let chunk: Data? = try autoreleasepool {
                    try input.read(upToCount: plaintextChunkSize)
                }
                guard let chunk, !chunk.isEmpty else { break }
                try autoreleasepool { try emitFrame(chunk) }
                wroteAnyChunk = true
            }
            if !wroteAnyChunk { try emitFrame(Data()) }
        }
        let recordEnd = output.offsetInFile
        try output.seek(toOffset: lengthFieldOffset)
        try output.write(contentsOf: beBytes(bodyLength))
        try output.seek(toOffset: recordEnd)
    }

    /// Reads an archive header without needing the passphrase. Only the file
    /// shape — version, entry count, record layout — is readable; the manifest
    /// is sealed, so describing a library's contents requires the passphrase.
    static func inspect(_ url: URL) throws -> Header {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let magicData = try handle.read(upToCount: currentMagic.count),
              magicData.count == currentMagic.count,
              magicData == legacyMagic || magicData == currentMagic else {
            throw BackupError.invalidArchive
        }
        // v1 carries a 16-bit header length, v2 a 32-bit one; the magic
        // decides which layout applies.
        let lengthFieldByteCount = magicData == legacyMagic ? 2 : 4
        guard let lengthData = try handle.read(upToCount: lengthFieldByteCount),
              lengthData.count == lengthFieldByteCount else {
            throw BackupError.invalidArchive
        }
        let headerLength = lengthFieldByteCount == 2
            ? readBE16(lengthData, at: 0)
            : Int(readBE32(lengthData, at: 0))
        guard headerLength > 0, headerLength <= maxHeaderLength else {
            throw BackupError.invalidArchive
        }
        guard let headerData = try handle.read(upToCount: headerLength),
              headerData.count == headerLength else {
            throw BackupError.invalidArchive
        }
        let header: Header
        do {
            header = try decoder.decode(Header.self, from: headerData)
        } catch {
            throw BackupError.invalidArchive
        }
        guard header.version >= 1, header.version <= currentFormatVersion else {
            throw BackupError.unsupportedVersion
        }
        guard header.entryCount >= 0 else { throw BackupError.invalidArchive }
        return header
    }

    /// Decrypts an archive into payloads the normal import path can ingest.
    /// Import deliberately reuses `VaultStore.importPayloads` so restored items
    /// receive new IDs and pass duplicate detection instead of overwriting
    /// anything already present.
    static func decodeArchive(
        at url: URL,
        passphrase: String
    ) throws -> ArchiveContents {
        let header = try inspect(url)
        switch header.version {
        case 1:
            return try decodeLegacyArchive(at: url, header: header, passphrase: passphrase)
        default:
            return try decodeStreamingArchive(at: url, header: header, passphrase: passphrase)
        }
    }

    /// Version-one reader. The whole sealed `ArchiveContents` JSON rode at
    /// the end of the file, so it has to be materialized in full; old backups
    /// keep importing, new exports never write this shape.
    private static func decodeLegacyArchive(
        at url: URL,
        header: Header,
        passphrase: String
    ) throws -> ArchiveContents {
        let file = try Data(contentsOf: url)
        let lengthBytes = file[
            file.index(file.startIndex, offsetBy: legacyMagic.count)
                ..< file.index(file.startIndex, offsetBy: legacyMagic.count + 2)
        ]
        let headerLength = Int(lengthBytes.reduce(UInt16(0)) { ($0 << 8) | UInt16($1) })
        let payloadStart = file.index(file.startIndex, offsetBy: legacyMagic.count + 2 + headerLength)
        guard payloadStart < file.endIndex else { throw BackupError.invalidArchive }
        let payload = Data(file[payloadStart...])

        let archiveKey: SymmetricKey
        do {
            archiveKey = try VaultCrypto.deriveKey(passphrase: passphrase, kdf: header.kdf)
        } catch {
            throw BackupError.invalidArchive
        }
        let plaintext: Data
        do {
            plaintext = try VaultCrypto.decrypt(payload, key: archiveKey, purpose: purpose)
        } catch {
            throw BackupError.wrongPassphrase
        }
        let contents: ArchiveContents
        do {
            contents = try decoder.decode(ArchiveContents.self, from: plaintext)
        } catch {
            throw BackupError.invalidArchive
        }
        try validate(contents, expectedEntryCount: header.entryCount)
        return contents
    }

    /// Version-two reader: walks the records one at a time, decrypting each
    /// frame and staging the plaintext of object records into one temp file.
    /// `objects` is then backed by slices of that file, so import keeps the
    /// whole vault addressable without ever holding it resident.
    private static func decodeStreamingArchive(
        at url: URL,
        header: Header,
        passphrase: String
    ) throws -> ArchiveContents {
        guard let sealedManifest = header.sealedManifest, let descriptors = header.records else {
            throw BackupError.invalidArchive
        }
        let archiveKey: SymmetricKey
        do {
            archiveKey = try VaultCrypto.deriveKey(passphrase: passphrase, kdf: header.kdf)
        } catch {
            throw BackupError.invalidArchive
        }
        let manifest: VaultManifest
        do {
            let manifestData = try VaultCrypto.decrypt(sealedManifest, key: archiveKey, purpose: purpose)
            manifest = try decoder.decode(VaultManifest.self, from: manifestData)
        } catch {
            // Same collapse as frame decryption: a wrong passphrase and a
            // damaged manifest are indistinguishable, as in the legacy reader.
            throw BackupError.wrongPassphrase
        }

        let input = try FileHandle(forReadingFrom: url)
        defer { try? input.close() }
        let prefixLength = currentMagic.count + 4
        guard let magicData = try input.read(upToCount: currentMagic.count),
              magicData == currentMagic,
              let lengthData = try input.read(upToCount: 4),
              lengthData.count == 4 else {
            throw BackupError.invalidArchive
        }
        let headerLength = Int(readBE32(lengthData, at: 0))
        guard headerLength > 0, headerLength <= maxHeaderLength,
              let headerData = try input.read(upToCount: headerLength),
              headerData.count == headerLength else {
            throw BackupError.invalidArchive
        }
        let contentStart = UInt64(prefixLength + headerLength)
        let fileLength = try input.seekToEnd()
        guard contentStart <= fileLength else { throw BackupError.invalidArchive }
        try input.seek(toOffset: contentStart)

        let workDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VaultBackupImport", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: workDirectory, withIntermediateDirectories: true)
        let stagingURL = workDirectory.appendingPathComponent("objects.staging")
        // Deliberately the default protection class: unlike the short-lived
        // decrypted temps, this file backs a restore that can run for many
        // minutes, and `complete` would fault every page once the device
        // locks mid-import.
        FileManager.default.createFile(atPath: stagingURL.path, contents: nil)
        // The staged plaintext must outlive this function: the mapped slices
        // inside the returned ArchiveContents reference the file. Nothing
        // deletes it deterministically, so the OS temp purge owns it.
        do {
            let staging = try FileHandle(forWritingTo: stagingURL)
            defer { try? staging.close() }
            var objectRanges: [String: Range<UInt64>] = [:]
            var thumbnails: [String: Data] = [:]
            var stagingOffset = UInt64(0)
            var consumedBytes = contentStart
            for descriptor in descriptors {
                guard let recordLengthData = try input.read(upToCount: 8),
                      recordLengthData.count == 8 else {
                    throw BackupError.invalidArchive
                }
                let bodyLength = readBE64(recordLengthData, at: 0)
                consumedBytes += 8
                guard bodyLength <= fileLength - consumedBytes else {
                    throw BackupError.invalidArchive
                }
                var remaining = bodyLength
                switch descriptor.kind {
                case .object:
                    let recordStart = stagingOffset
                    while remaining > 0 {
                        let chunk = try readFrame(from: input, remaining: &remaining, archiveKey: archiveKey)
                        try staging.write(contentsOf: chunk)
                        stagingOffset += UInt64(chunk.count)
                    }
                    objectRanges[descriptor.key] = recordStart..<stagingOffset
                case .thumbnail:
                    guard bodyLength <= UInt64(maxThumbnailRecordLength) else {
                        throw BackupError.invalidArchive
                    }
                    var data = Data()
                    data.reserveCapacity(Int(bodyLength))
                    while remaining > 0 {
                        let chunk = try readFrame(from: input, remaining: &remaining, archiveKey: archiveKey)
                        data.append(chunk)
                    }
                    thumbnails[descriptor.key] = data
                }
                consumedBytes += bodyLength
            }
            // Trailing bytes mean the file was truncated mid-record or has
            // data the header does not describe; both are damaged archives.
            guard consumedBytes == fileLength else { throw BackupError.invalidArchive }

            let mappedObjects = try Data(contentsOf: stagingURL, options: .mappedIfSafe)
            var objects: [String: Data] = [:]
            objects.reserveCapacity(objectRanges.count)
            for (key, range) in objectRanges {
                objects[key] = mappedObjects[Int(range.lowerBound)..<Int(range.upperBound)]
            }
            let contents = ArchiveContents(
                manifest: manifest,
                objects: objects,
                thumbnails: thumbnails.isEmpty ? nil : thumbnails
            )
            try validate(contents, expectedEntryCount: header.entryCount)
            return contents
        } catch {
            try? FileManager.default.removeItem(at: workDirectory)
            throw error
        }
    }

    /// Reads one sealed frame and decrypts it under the archive key,
    /// decrementing `remaining` by the exact frame byte count so a record's
    /// body is fully consumed even when its last frame is short.
    private static func readFrame(
        from input: FileHandle,
        remaining: inout UInt64,
        archiveKey: SymmetricKey
    ) throws -> Data {
        guard let lengthData = try input.read(upToCount: 4), lengthData.count == 4 else {
            throw BackupError.invalidArchive
        }
        let frameLength = Int(readBE32(lengthData, at: 0))
        guard frameLength > 0,
              frameLength <= maxSealedFrameLength,
              UInt64(frameLength + 4) <= remaining,
              let frame = try input.read(upToCount: frameLength),
              frame.count == frameLength else {
            throw BackupError.invalidArchive
        }
        remaining -= UInt64(frameLength + 4)
        do {
            return try VaultCrypto.decrypt(frame, key: archiveKey, purpose: purpose)
        } catch {
            // VaultCrypto collapses every seal failure to invalidPassphrase.
            // A damaged frame is indistinguishable from a wrong passphrase,
            // and the legacy reader surfaced both the same way too.
            throw BackupError.wrongPassphrase
        }
    }

    /// Converts a decoded archive into import payloads, preserving the
    /// user-visible metadata that survives a round trip.
    static func importPayloads(from contents: ArchiveContents) throws -> [ImportPayload] {
        try validate(contents, expectedEntryCount: nil)
        return try contents.manifest.entries.map { entry in
            guard let data = contents.objects[entry.blobName] else {
                throw BackupError.incompleteArchive
            }
            return ImportPayload(
                data: data,
                originalName: entry.originalName,
                contentType: entry.contentType,
                kind: entry.kind,
                capturedAt: entry.capturedAt,
                sourceURL: entry.sourceURL,
                sourceApplication: entry.sourceApplication,
                displayTitle: entry.linkTitle,
                displaySubtitle: entry.linkSubtitle,
                thumbnailData: contents.thumbnails?[entry.id.uuidString],
                restorationMetadata: entry
            )
        }
    }

    /// The version-one byte layout, kept so fixtures for the legacy reader
    /// are produced by the same encoding that used to write it. Production
    /// export only writes version two.
    static func makeVersionOneArchive(
        contents: ArchiveContents,
        passphrase: String
    ) throws -> Data {
        try validate(contents, expectedEntryCount: nil)
        let kdf = try VaultCrypto.makeKDFConfig()
        let archiveKey = try VaultCrypto.deriveKey(passphrase: passphrase, kdf: kdf)
        let payloadData = try encoder.encode(contents)
        let payload = try VaultCrypto.encrypt(payloadData, key: archiveKey, purpose: purpose)
        let header = Header(
            version: 1,
            createdAt: Date(),
            entryCount: contents.manifest.entries.count,
            kdf: kdf
        )
        let headerData = try encoder.encode(header)
        guard headerData.count <= Int(UInt16.max) else { throw BackupError.invalidArchive }
        var file = legacyMagic
        file.append(beBytes(UInt16(headerData.count)))
        file.append(headerData)
        file.append(payload)
        return file
    }

    /// Manifest invariants the importer relies on, checked before any bytes
    /// are written so export refuses to produce an archive decode would
    /// reject.
    private static func validateManifestStructure(
        _ manifest: VaultManifest,
        expectedEntryCount: Int?
    ) throws {
        let entries = manifest.entries
        let folders = manifest.folders ?? []
        if let expectedEntryCount, entries.count != expectedEntryCount {
            throw BackupError.incompleteArchive
        }

        let entryIDs = Set(entries.map(\.id))
        let blobNames = Set(entries.map(\.blobName))
        let folderIDs = Set(folders.map(\.id))
        guard entryIDs.count == entries.count,
              blobNames.count == entries.count,
              folderIDs.count == folders.count,
              entries.allSatisfy({ $0.folderID.map(folderIDs.contains) ?? true }) else {
            throw BackupError.incompleteArchive
        }

        let parentByFolderID = Dictionary(uniqueKeysWithValues: folders.map { ($0.id, $0.parentID) })
        for folder in folders {
            var visited = Set<UUID>()
            var currentID: UUID? = folder.id
            while let id = currentID {
                guard visited.insert(id).inserted,
                      let parent = parentByFolderID[id] else {
                    throw BackupError.incompleteArchive
                }
                if let parent, !folderIDs.contains(parent) {
                    throw BackupError.incompleteArchive
                }
                currentID = parent
            }
        }
    }

    private static func validate(
        _ contents: ArchiveContents,
        expectedEntryCount: Int?
    ) throws {
        try validateManifestStructure(contents.manifest, expectedEntryCount: expectedEntryCount)

        let blobNames = Set(contents.manifest.entries.map(\.blobName))
        guard Set(contents.objects.keys) == blobNames else {
            throw BackupError.incompleteArchive
        }

        if let thumbnails = contents.thumbnails {
            let expectedThumbnailIDs = Set(
                contents.manifest.entries.compactMap { $0.thumbnailBlobName == nil ? nil : $0.id.uuidString }
            )
            guard Set(thumbnails.keys) == expectedThumbnailIDs else {
                throw BackupError.incompleteArchive
            }
        }
    }

    private static func beBytes(_ value: UInt16) -> Data {
        var bigEndianValue = value.bigEndian
        return withUnsafeBytes(of: &bigEndianValue) { Data($0) }
    }

    private static func beBytes(_ value: UInt32) -> Data {
        var bigEndianValue = value.bigEndian
        return withUnsafeBytes(of: &bigEndianValue) { Data($0) }
    }

    private static func beBytes(_ value: UInt64) -> Data {
        var bigEndianValue = value.bigEndian
        return withUnsafeBytes(of: &bigEndianValue) { Data($0) }
    }

    private static func readBE16(_ data: Data, at offset: Int) -> Int {
        Int(data[data.startIndex + offset]) << 8 | Int(data[data.startIndex + offset + 1])
    }

    private static func readBE32(_ data: Data, at offset: Int) -> UInt32 {
        var value: UInt32 = 0
        for index in 0..<4 {
            value = (value << 8) | UInt32(data[data.startIndex + offset + index])
        }
        return value
    }

    private static func readBE64(_ data: Data, at offset: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<8 {
            value = (value << 8) | UInt64(data[data.startIndex + offset + index])
        }
        return value
    }
}
