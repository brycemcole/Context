import CommonCrypto
import Compression
import CryptoKit
import Foundation
import Security

enum VaultCrypto {
    static let currentIterations = 650_000
    static let keyByteCount = 32
    static let currentKDFAlgorithm = "PBKDF2-HMAC-SHA512"
    private static let sealedEnvelopeMagic = Data([0x43, 0x54, 0x58, 0x32]) // CTX2
    private static let subkeySaltByteCount = 32
    private static let blobMagic = Data([0x56, 0x4C, 0x54, 0x32]) // VLT2
    private static let paddedBlobMagic = Data([0x56, 0x4C, 0x50, 0x31]) // VLP1
    fileprivate static let streamingBlobMagicV3 = Data([0x56, 0x4C, 0x54, 0x33]) // VLT3
    fileprivate static let streamingBlobMagicV4 = Data([0x56, 0x4C, 0x54, 0x34]) // VLT4
    fileprivate static let streamingBlobMagicV5 = Data([0x56, 0x4C, 0x54, 0x35]) // VLT5
    fileprivate static let streamingBlobMagicV6 = Data([0x56, 0x4C, 0x54, 0x36]) // VLT6
    fileprivate static let streamingChunkSize = 4 * 1024 * 1024
    fileprivate static let streamingFooterMarker = UInt32.max
    private static let sealedEnvelopeOverhead = 4 + 32 + 12 + 16
    private static let streamingTrailerByteCount = 4 + 4 + 56 + 28
    private static let rawChunk: UInt8 = 0
    private static let compressedChunk: UInt8 = 1
    private static let lzmaChunk: UInt8 = 2
    static let compactEncodingDefaultsKey = "storage.optimizationEnabled"

    static var prefersCompactEncoding: Bool {
        VaultStorageOptimization.isEnabled()
    }

    fileprivate enum StreamingFormat {
        case v3, v4, v5, v6

        init?(magic: Data?) {
            switch magic {
            case VaultCrypto.streamingBlobMagicV3: self = .v3
            case VaultCrypto.streamingBlobMagicV4: self = .v4
            case VaultCrypto.streamingBlobMagicV5: self = .v5
            case VaultCrypto.streamingBlobMagicV6: self = .v6
            default: return nil
            }
        }

        var requiresFooter: Bool { self != .v3 }

        var footerByteCount: Int { self == .v6 ? 56 : 48 }

        var subkeyFormat: String? {
            switch self {
            case .v3, .v4: nil
            case .v5: "stream-v5"
            case .v6: "stream-v6"
            }
        }

        func chunkAAD(purpose: String, index: UInt64) -> Data {
            switch self {
            case .v3, .v4: Data("\(purpose):chunk:\(index)".utf8)
            case .v5: Data("\(purpose):v5:chunk:\(index)".utf8)
            case .v6: Data("\(purpose):v6:chunk:\(index)".utf8)
            }
        }

        func footerAAD(purpose: String) -> Data {
            switch self {
            case .v3, .v4: Data("\(purpose):footer".utf8)
            case .v5: Data("\(purpose):v5:footer".utf8)
            case .v6: Data("\(purpose):v6:footer".utf8)
            }
        }
    }

    fileprivate struct StreamingFooter {
        let chunkCount: UInt64
        let plaintextSize: UInt64
        let digest: Data
        let paddingLength: UInt64
    }

    static func makeConfig() throws -> VaultConfig {
        return VaultConfig(
            version: 3,
            vaultId: UUID(),
            createdAt: Date(),
            kdf: try makeKDFConfig(),
            keyWrappingVersion: 2
        )
    }

    static func makeKDFConfig() throws -> KDFConfig {
        KDFConfig(
            algorithm: currentKDFAlgorithm,
            iterations: currentIterations,
            saltBase64: try randomData(byteCount: 32).base64EncodedString(),
            keyByteCount: keyByteCount
        )
    }

    static func deriveKey(passphrase: String, config: VaultConfig) throws -> SymmetricKey {
        try deriveKey(passphrase: passphrase, kdf: config.kdf)
    }

    static func deriveKey(passphrase: String, kdf: KDFConfig) throws -> SymmetricKey {
        let pseudoRandomAlgorithm: CCPseudoRandomAlgorithm
        switch kdf.algorithm {
        case "PBKDF2-HMAC-SHA256":
            pseudoRandomAlgorithm = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256)
        case currentKDFAlgorithm:
            pseudoRandomAlgorithm = CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA512)
        default:
            throw VaultError.invalidVaultConfig
        }
        guard kdf.keyByteCount == keyByteCount,
              (1...10_000_000).contains(kdf.iterations),
              let salt = Data(base64Encoded: kdf.saltBase64),
              (16...64).contains(salt.count)
        else {
            throw VaultError.invalidVaultConfig
        }

        let password = Array(passphrase.utf8)
        var derivedKey = Data(repeating: 0, count: kdf.keyByteCount)

        let status = derivedKey.withUnsafeMutableBytes { derivedBytes in
            salt.withUnsafeBytes { saltBytes in
                CCKeyDerivationPBKDF(
                    CCPBKDFAlgorithm(kCCPBKDF2),
                    passphrase,
                    password.count,
                    saltBytes.bindMemory(to: UInt8.self).baseAddress,
                    salt.count,
                    pseudoRandomAlgorithm,
                    UInt32(kdf.iterations),
                    derivedBytes.bindMemory(to: UInt8.self).baseAddress,
                    kdf.keyByteCount
                )
            }
        }

        guard status == kCCSuccess else {
            throw VaultError.cryptoFailed
        }

        return SymmetricKey(data: derivedKey)
    }

    static func makeMasterKey() throws -> SymmetricKey {
        SymmetricKey(data: try randomData(byteCount: keyByteCount))
    }

    static func wrapMasterKey(_ masterKey: SymmetricKey, using wrappingKey: SymmetricKey, purpose: String) throws -> String {
        let raw = masterKey.withUnsafeBytes { Data($0) }
        return try encrypt(raw, key: wrappingKey, purpose: purpose).base64EncodedString()
    }

    static func unwrapMasterKey(_ wrappedBase64: String, using wrappingKey: SymmetricKey, purpose: String) throws -> SymmetricKey {
        guard let wrapped = Data(base64Encoded: wrappedBase64) else { throw VaultError.invalidVaultConfig }
        let raw = try decrypt(wrapped, key: wrappingKey, purpose: purpose)
        guard raw.count == keyByteCount else { throw VaultError.invalidVaultConfig }
        return SymmetricKey(data: raw)
    }

    static func makeRecoveryCode() throws -> String {
        let alphabet = Array("ABCDEFGHJKLMNPQRSTUVWXYZ23456789")
        let bytes = try randomData(byteCount: 20)
        let characters = bytes.map { alphabet[Int($0) % alphabet.count] }
        return stride(from: 0, to: characters.count, by: 5)
            .map { String(characters[$0..<min($0 + 5, characters.count)]) }
            .joined(separator: "-")
    }

    /// Accepts a recovery code typed in any case, with or without dashes or spaces.
    static func normalizedRecoveryCode(_ code: String) -> String {
        let characters = Array(code.uppercased().filter { $0.isLetter || $0.isNumber })
        guard characters.count == 20 else { return code.uppercased() }
        return stride(from: 0, to: 20, by: 5)
            .map { String(characters[$0..<($0 + 5)]) }
            .joined(separator: "-")
    }

    static func recoverMasterKey(recoveryCode: String, config: VaultConfig) throws -> SymmetricKey {
        guard let kdf = config.recoveryKDF,
              let wrapped = config.recoveryWrappedMasterKeyBase64 else {
            throw VaultError.invalidPassphrase
        }
        let recoveryKey = try deriveKey(passphrase: normalizedRecoveryCode(recoveryCode), kdf: kdf)
        return try unwrapMasterKey(
            wrapped,
            using: recoveryKey,
            purpose: "recovery-master-key:\(config.vaultId.uuidString)"
        )
    }

    static func encrypt(_ data: Data, key: SymmetricKey, purpose: String) throws -> Data {
        let salt = try randomData(byteCount: subkeySaltByteCount)
        let derivedKey = purposeDerivedKey(from: key, salt: salt, purpose: purpose, format: "sealed-v2")
        let sealedBox = try AES.GCM.seal(
            data,
            using: derivedKey,
            authenticating: Data("CTX2:\(purpose)".utf8)
        )
        guard let combined = sealedBox.combined else {
            throw VaultError.cryptoFailed
        }
        return sealedEnvelopeMagic + salt + combined
    }

    static func decrypt(_ data: Data, key: SymmetricKey, purpose: String) throws -> Data {
        do {
            if data.starts(with: sealedEnvelopeMagic) {
                guard data.count > sealedEnvelopeMagic.count + subkeySaltByteCount else {
                    throw VaultError.cryptoFailed
                }
                let saltStart = sealedEnvelopeMagic.count
                let saltEnd = saltStart + subkeySaltByteCount
                let salt = Data(data[saltStart..<saltEnd])
                let derivedKey = purposeDerivedKey(from: key, salt: salt, purpose: purpose, format: "sealed-v2")
                let sealedBox = try AES.GCM.SealedBox(combined: Data(data.dropFirst(saltEnd)))
                return try AES.GCM.open(
                    sealedBox,
                    using: derivedKey,
                    authenticating: Data("CTX2:\(purpose)".utf8)
                )
            }
            // Legacy manifests, wrapped keys, and small blobs used the master
            // key directly. Keep this reader indefinitely for old vaults.
            let sealedBox = try AES.GCM.SealedBox(combined: data)
            return try AES.GCM.open(sealedBox, using: key, authenticating: Data(purpose.utf8))
        } catch {
            VaultPrivacyLog.warning("passphrase unlock failed", category: "crypto")
            throw VaultError.invalidPassphrase
        }
    }

    static func encryptBlob(
        _ data: Data,
        key: SymmetricKey,
        purpose: String,
        attemptCompression: Bool = true,
        compactEncoding: Bool = false
    ) throws -> Data {
        var flag = rawChunk
        var payload = data
        if attemptCompression, let lzfse = compress(data), lzfse.count < data.count {
            flag = compressedChunk
            payload = lzfse
            if compactEncoding, let lzma = compress(data, algorithm: COMPRESSION_LZMA), lzma.count < lzfse.count {
                flag = lzmaChunk
                payload = lzma
            }
        }
        var envelope = paddedBlobMagic
        envelope.append(flag)
        appendUInt64(UInt64(data.count), to: &envelope)
        appendUInt64(UInt64(payload.count), to: &envelope)
        envelope.append(payload)
        let sealedByteCount = UInt64(envelope.count + sealedEnvelopeOverhead)
        envelope.append(Data(count: Int(padmeLength(sealedByteCount) - sealedByteCount)))
        return try encrypt(envelope, key: key, purpose: purpose)
    }

    static func decryptBlob(_ encrypted: Data, key: SymmetricKey, purpose: String) throws -> Data {
        let envelope = try decrypt(encrypted, key: key, purpose: purpose)
        if envelope.count >= 21, envelope.prefix(4) == paddedBlobMagic {
            let payloadSize = readUInt64(envelope, at: 13)
            guard payloadSize <= UInt64(envelope.count - 21) else { throw VaultError.cryptoFailed }
            let payloadStart = envelope.startIndex + 21
            return try unpackBlobPayload(
                Data(envelope[payloadStart..<payloadStart + Int(payloadSize)]),
                flag: envelope[envelope.startIndex + 4],
                originalSize: readUInt64(envelope, at: 5)
            )
        }
        guard envelope.count >= 13, envelope.prefix(4) == blobMagic else {
            return envelope // Version 1 blobs were encrypted without a compression envelope.
        }
        return try unpackBlobPayload(
            Data(envelope.dropFirst(13)),
            flag: envelope[envelope.startIndex + 4] == compressedChunk ? compressedChunk : rawChunk,
            originalSize: readUInt64(envelope, at: 5)
        )
    }

    private static func unpackBlobPayload(_ payload: Data, flag: UInt8, originalSize: UInt64) throws -> Data {
        guard originalSize <= UInt64(Int.max), originalSize <= 8 * 1024 * 1024 * 1024 else {
            throw VaultError.invalidVaultConfig
        }
        switch flag {
        case compressedChunk:
            return try decompress(payload, originalSize: Int(originalSize), algorithm: COMPRESSION_LZFSE)
        case lzmaChunk:
            return try decompress(payload, originalSize: Int(originalSize), algorithm: COMPRESSION_LZMA)
        default:
            guard payload.count == Int(originalSize) else { throw VaultError.cryptoFailed }
            return payload
        }
    }

    static func encryptFile(
        at sourceURL: URL,
        to destinationURL: URL,
        key: SymmetricKey,
        purpose: String,
        compactEncoding: Bool = prefersCompactEncoding
    ) throws -> Int64 {
        try encryptFileReturningPlaintextHash(
            at: sourceURL,
            to: destinationURL,
            key: key,
            purpose: purpose,
            compactEncoding: compactEncoding
        ).encryptedByteCount
    }

    /// Encrypts in one pass and reports the SHA-256 of the plaintext, which
    /// the stream already computes for the authenticated footer. Callers that
    /// also record a `contentHash` avoid a second full read of the source.
    static func encryptFileReturningPlaintextHash(
        at sourceURL: URL,
        to destinationURL: URL,
        key: SymmetricKey,
        purpose: String,
        compactEncoding: Bool = prefersCompactEncoding
    ) throws -> (encryptedByteCount: Int64, contentHash: String) {
        let temporaryURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).partial-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: temporaryURL.path, contents: nil)
        let input = try FileHandle(forReadingFrom: sourceURL)
        let output = try FileHandle(forWritingTo: temporaryURL)
        do {
            let format = StreamingFormat.v6
            let salt = try randomData(byteCount: subkeySaltByteCount)
            let fileKey = purposeDerivedKey(from: key, salt: salt, purpose: purpose, format: "stream-v6")
            try output.write(contentsOf: streamingBlobMagicV6)
            try output.write(contentsOf: salt)
            var writtenBytes = UInt64(streamingBlobMagicV6.count + salt.count)
            var index: UInt64 = 0
            var totalPlaintextBytes: UInt64 = 0
            var plaintextHasher = SHA256()
            var attemptsCompression = true
            /*
             FileHandle.read hands back autoreleased Data, so a bare loop
             pins every chunk until the enclosing pool drains — importing a
             multi-GB file becomes fully resident and iOS kills the process.
             Draining per chunk is what keeps this pass streaming.
             */
            while true {
                let chunk: Data? = try autoreleasepool {
                    try input.read(upToCount: streamingChunkSize)
                }
                guard let chunk, !chunk.isEmpty else { break }
                plaintextHasher.update(data: chunk)
                totalPlaintextBytes += UInt64(chunk.count)
                let sealed: Data = try autoreleasepool {
                    let compressed = attemptsCompression ? compressedChunkBody(chunk, compactEncoding: compactEncoding) : nil
                    // Photos and video are already compressed; a first chunk
                    // that does not shrink means the rest will not either.
                    if index == 0, compressed == nil { attemptsCompression = false }
                    var framed = Data(capacity: (compressed?.body.count ?? chunk.count) + 1)
                    framed.append(compressed?.flag ?? rawChunk)
                    framed.append(compressed?.body ?? chunk)
                    let box = try AES.GCM.seal(
                        framed,
                        using: fileKey,
                        authenticating: format.chunkAAD(purpose: purpose, index: index)
                    )
                    guard let combined = box.combined, combined.count <= Int(UInt32.max) else { throw VaultError.cryptoFailed }
                    return combined
                }
                try writeUInt32(UInt32(sealed.count), to: output)
                try output.write(contentsOf: sealed)
                writtenBytes += 4 + UInt64(sealed.count)
                index += 1
            }
            let digest = plaintextHasher.finalize()
            let unpaddedByteCount = writtenBytes + UInt64(streamingTrailerByteCount)
            let paddingLength = padmeLength(unpaddedByteCount) - unpaddedByteCount
            var footer = Data()
            appendUInt64(index, to: &footer)
            appendUInt64(totalPlaintextBytes, to: &footer)
            footer.append(contentsOf: digest)
            appendUInt64(paddingLength, to: &footer)
            let footerBox = try AES.GCM.seal(
                footer,
                using: fileKey,
                authenticating: format.footerAAD(purpose: purpose)
            )
            guard let combinedFooter = footerBox.combined else { throw VaultError.cryptoFailed }
            try writeUInt32(streamingFooterMarker, to: output)
            try writeUInt32(UInt32(combinedFooter.count), to: output)
            try output.write(contentsOf: combinedFooter)
            try writeRandomPadding(byteCount: paddingLength, to: output)
            try input.close()
            try output.synchronize()
            try output.close()
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: temporaryURL.path)
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: temporaryURL)
            } else {
                try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
            }
            let encryptedByteCount = (try destinationURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
            let contentHash = digest.map { String(format: "%02x", $0) }.joined()
            return (encryptedByteCount, contentHash)
        } catch {
            try? input.close()
            try? output.close()
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    static func isStreamingBlob(at url: URL) -> Bool {
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }
        return StreamingFormat(magic: try? handle.read(upToCount: 4)) != nil
    }

    static func decryptFile(at sourceURL: URL, to destinationURL: URL, key: SymmetricKey, purpose: String) throws {
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        guard let format = StreamingFormat(magic: try input.read(upToCount: 4)) else {
            throw VaultError.invalidVaultConfig
        }
        let decryptionKey = try streamingKey(for: format, input: input, key: key, purpose: purpose)
        let temporaryURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).partial-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: temporaryURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: temporaryURL)
        do {
            var index: UInt64 = 0
            var totalPlaintextBytes: UInt64 = 0
            var plaintextHasher = SHA256()
            var verifiedFooter = !format.requiresFooter
            while true {
                guard let lengthData = try input.read(upToCount: 4), !lengthData.isEmpty else { break }
                guard lengthData.count == 4 else { throw VaultError.cryptoFailed }
                let length = lengthData.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                if format.requiresFooter, length == streamingFooterMarker {
                    let footer = try readStreamingFooter(
                        read: { try input.read(upToCount: $0) ?? Data() },
                        format: format,
                        key: decryptionKey,
                        purpose: purpose
                    )
                    guard footer.chunkCount == index,
                          footer.plaintextSize == totalPlaintextBytes,
                          footer.digest == Data(plaintextHasher.finalize()),
                          try remainingByteCount(in: input) == footer.paddingLength else {
                        throw VaultError.cryptoFailed
                    }
                    verifiedFooter = true
                    break
                }
                guard length >= 28, length <= UInt32(streamingChunkSize + 64) else { throw VaultError.cryptoFailed }
                // See encryptFile: without the pool drain the ciphertext
                // chunks accumulate for the whole file.
                let plaintext: Data = try autoreleasepool {
                    guard let encrypted = try input.read(upToCount: Int(length)),
                          encrypted.count == Int(length) else { throw VaultError.cryptoFailed }
                    return try openStreamingChunk(encrypted, format: format, key: decryptionKey, purpose: purpose, index: index)
                }
                plaintextHasher.update(data: plaintext)
                totalPlaintextBytes += UInt64(plaintext.count)
                try output.write(contentsOf: plaintext)
                index += 1
            }
            guard verifiedFooter else { throw VaultError.cryptoFailed }
            try output.synchronize()
            try output.close()
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: temporaryURL.path)
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: temporaryURL)
            } else {
                try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
            }
        } catch {
            try? output.close()
            try? FileManager.default.removeItem(at: temporaryURL)
            throw error
        }
    }

    static func sha256File(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        // Pool drain per chunk — see encryptFile for why this is required
        // for the read to stay streaming.
        while true {
            let chunk: Data? = try autoreleasepool {
                try handle.read(upToCount: 4 * 1024 * 1024)
            }
            guard let chunk, !chunk.isEmpty else { break }
            hasher.update(data: chunk)
        }
        return Data(hasher.finalize()).map { String(format: "%02x", $0) }.joined()
    }

    static func removeAbandonedPartialFiles(in directory: URL) {
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil
        ) else { return }
        for file in files where file.lastPathComponent.hasPrefix(".") && file.lastPathComponent.contains(".partial-") {
            try? FileManager.default.removeItem(at: file)
        }
    }

    /// Padmé length hiding: rounds a size up so that only O(log log n) bits of
    /// it remain visible, costing at most ~12% on tiny files and ~1–3% on
    /// large media. Stored sizes then no longer fingerprint a known file.
    static func padmeLength(_ length: UInt64) -> UInt64 {
        guard length > 1 else { return length }
        let exponent = UInt64(63 - length.leadingZeroBitCount)
        let exponentBits = UInt64(64 - exponent.leadingZeroBitCount)
        let mask = (UInt64(1) << (exponent - exponentBits)) - 1
        return (length + mask) & ~mask
    }

    fileprivate static func streamingKey(
        for format: StreamingFormat,
        input: FileHandle,
        key: SymmetricKey,
        purpose: String
    ) throws -> SymmetricKey {
        // VLT3/VLT4 carry no salt; the stream starts right after the magic.
        guard format.subkeyFormat != nil else { return key }
        guard let salt = try input.read(upToCount: subkeySaltByteCount) else { throw VaultError.cryptoFailed }
        return try streamingKey(for: format, salt: salt, key: key, purpose: purpose)
    }

    fileprivate static func streamingKey(
        for format: StreamingFormat,
        salt: Data,
        key: SymmetricKey,
        purpose: String
    ) throws -> SymmetricKey {
        guard let subkeyFormat = format.subkeyFormat else { return key }
        guard salt.count == subkeySaltByteCount else { throw VaultError.cryptoFailed }
        return purposeDerivedKey(from: key, salt: salt, purpose: purpose, format: subkeyFormat)
    }

    fileprivate static func openStreamingChunk(
        _ encrypted: Data,
        format: StreamingFormat,
        key: SymmetricKey,
        purpose: String,
        index: UInt64
    ) throws -> Data {
        let opened = try AES.GCM.open(
            AES.GCM.SealedBox(combined: encrypted),
            using: key,
            authenticating: format.chunkAAD(purpose: purpose, index: index)
        )
        guard format == .v6 else { return opened }
        guard let flag = opened.first else { throw VaultError.cryptoFailed }
        let body = Data(opened.dropFirst())
        switch flag {
        case rawChunk: return body
        case compressedChunk: return try decompressChunk(body, algorithm: COMPRESSION_LZFSE)
        case lzmaChunk: return try decompressChunk(body, algorithm: COMPRESSION_LZMA)
        default: throw VaultError.cryptoFailed
        }
    }

    fileprivate static func readStreamingFooter(
        read byteCount: (Int) throws -> Data,
        format: StreamingFormat,
        key: SymmetricKey,
        purpose: String
    ) throws -> StreamingFooter {
        let footerLengthData = try byteCount(4)
        guard footerLengthData.count == 4 else { throw VaultError.cryptoFailed }
        let footerLength = footerLengthData.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
        guard footerLength >= 28, footerLength <= 256 else { throw VaultError.cryptoFailed }
        let encryptedFooter = try byteCount(Int(footerLength))
        guard encryptedFooter.count == Int(footerLength) else { throw VaultError.cryptoFailed }
        let footer = try AES.GCM.open(
            AES.GCM.SealedBox(combined: encryptedFooter),
            using: key,
            authenticating: format.footerAAD(purpose: purpose)
        )
        guard footer.count == format.footerByteCount else { throw VaultError.cryptoFailed }
        return StreamingFooter(
            chunkCount: readUInt64(footer, at: 0),
            plaintextSize: readUInt64(footer, at: 8),
            digest: Data(footer[(footer.startIndex + 16)..<(footer.startIndex + 48)]),
            paddingLength: format == .v6 ? readUInt64(footer, at: 48) : 0
        )
    }

    private static func remainingByteCount(in handle: FileHandle) throws -> UInt64 {
        let position = try handle.offset()
        let end = try handle.seekToEnd()
        try handle.seek(toOffset: position)
        return end - position
    }

    private static func writeRandomPadding(byteCount: UInt64, to output: FileHandle) throws {
        // Padding sits outside the ciphertext, so it must be random: a run of
        // zeros would reveal exactly how much of the file is padding.
        var remaining = byteCount
        while remaining > 0 {
            let count = Int(min(remaining, 1024 * 1024))
            try autoreleasepool {
                try output.write(contentsOf: try randomData(byteCount: count))
            }
            remaining -= UInt64(count)
        }
    }

    private static func writeUInt32(_ value: UInt32, to output: FileHandle) throws {
        var bigEndian = value.bigEndian
        try withUnsafeBytes(of: &bigEndian) { try output.write(contentsOf: Data($0)) }
    }

    private static func appendUInt64(_ value: UInt64, to data: inout Data) {
        var bigEndian = value.bigEndian
        withUnsafeBytes(of: &bigEndian) { data.append(contentsOf: $0) }
    }

    private static func readUInt64(_ data: Data, at offset: Int) -> UInt64 {
        let start = data.startIndex + offset
        return data[start..<(start + 8)].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
    }

    /// LZFSE doubles as a cheap probe: LZMA is only attempted on chunks that
    /// already shrink, so incompressible media never pays LZMA's cost.
    private static func compressedChunkBody(_ chunk: Data, compactEncoding: Bool = false) -> (flag: UInt8, body: Data)? {
        guard let lzfse = compress(chunk), lzfse.count < chunk.count - chunk.count / 32 else { return nil }
        if compactEncoding, let lzma = compress(chunk, algorithm: COMPRESSION_LZMA), lzma.count < lzfse.count {
            return (lzmaChunk, lzma)
        }
        return (compressedChunk, lzfse)
    }

    private static func compress(_ data: Data, algorithm: compression_algorithm = COMPRESSION_LZFSE) -> Data? {
        guard !data.isEmpty else { return Data() }
        guard data.count <= 64 * 1024 * 1024 else { return nil }
        let capacity = data.count + max(256, data.count / 16)
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                compression_encode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    source.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, algorithm
                )
            }
        }
        guard written > 0 else { return nil }
        output.removeSubrange(written..<output.count)
        return output
    }

    private static func decompress(_ data: Data, originalSize: Int, algorithm: compression_algorithm) throws -> Data {
        guard originalSize > 0 else { return Data() }
        var output = Data(count: originalSize)
        let written = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                compression_decode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!, originalSize,
                    source.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, algorithm
                )
            }
        }
        guard written == originalSize else { throw VaultError.cryptoFailed }
        return output
    }

    private static func decompressChunk(_ data: Data, algorithm: compression_algorithm) throws -> Data {
        guard !data.isEmpty else { throw VaultError.cryptoFailed }
        var output = Data(count: streamingChunkSize)
        let written = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                compression_decode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!, streamingChunkSize,
                    source.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, algorithm
                )
            }
        }
        guard written > 0 else { throw VaultError.cryptoFailed }
        output.removeSubrange(written..<output.count)
        return output
    }

    static func randomData(byteCount: Int) throws -> Data {
        var data = Data(repeating: 0, count: byteCount)
        let status = data.withUnsafeMutableBytes { bytes in
            SecRandomCopyBytes(kSecRandomDefault, byteCount, bytes.bindMemory(to: UInt8.self).baseAddress!)
        }
        guard status == errSecSuccess else {
            throw VaultError.cryptoFailed
        }
        return data
    }

    private static func purposeDerivedKey(
        from key: SymmetricKey,
        salt: Data,
        purpose: String,
        format: String
    ) -> SymmetricKey {
        HKDF<SHA256>.deriveKey(
            inputKeyMaterial: key,
            salt: salt,
            info: Data("Context|\(format)|\(purpose)".utf8),
            outputByteCount: keyByteCount
        )
    }
}

extension VaultCrypto {
    /// Random-access reader for a VLT5/VLT6 streaming blob. Each 4MB chunk is
    /// independently AES-GCM sealed, so any plaintext byte range can be
    /// served by decrypting just the chunks it overlaps, instead of decrypting
    /// the whole file up front. Used to let video playback start immediately
    /// instead of waiting on a full decrypt-to-disk pass.
    ///
    /// The source may be an iCloud Drive placeholder rather than a fully
    /// downloaded file. Reads then wait out on-demand materialization (with
    /// periodic download nudges) instead of failing, which is what lets
    /// playback stream the encrypted blob straight from the cloud; see
    /// `tolerantRead`.
    ///
    /// Scope: VLT5 and VLT6. Older blobs fail to construct this reader;
    /// callers should fall back to `decryptFile`.
    ///
    /// This intentionally skips the footer's whole-file SHA-256 check (that
    /// digest only becomes verifiable once every chunk has been read, which
    /// defeats the point of random access). Each chunk still authenticates
    /// itself via its own GCM tag, so a tampered chunk still fails to open;
    /// this is a read-only fast path for local playback, not a replacement
    /// for the fully verified decrypt used by export/backup. VLT6 chunks may
    /// be compressed, so their plaintext layout comes from the authenticated
    /// footer rather than from ciphertext lengths.
    final class StreamingBlobReader {
        private struct ChunkInfo {
            let ciphertextOffset: UInt64
            let cipherLength: UInt32
            let plaintextLength: Int
            let plaintextOffset: UInt64
        }

        let totalPlaintextSize: UInt64
        private let sourceURL: URL
        private let handle: FileHandle
        private let format: StreamingFormat
        private let decryptionKey: SymmetricKey
        private let purpose: String
        private let chunks: [ChunkInfo]
        private static let gcmOverhead = 28

        init(sourceURL: URL, key: SymmetricKey, purpose: String) throws {
            let handle = try FileHandle(forReadingFrom: sourceURL)
            do {
                guard let format = StreamingFormat(
                    magic: try Self.readExact(from: handle, sourceURL: sourceURL, at: 0, byteCount: 4)
                ), format == .v5 || format == .v6 else {
                    throw VaultError.invalidVaultConfig
                }
                let decryptionKey = try streamingKey(
                    for: format,
                    salt: try Self.readExact(from: handle, sourceURL: sourceURL, at: 4, byteCount: subkeySaltByteCount),
                    key: key,
                    purpose: purpose
                )

                var cipherChunks: [(offset: UInt64, length: UInt32)] = []
                var footer: StreamingFooter?
                var cursor: UInt64 = 4 + UInt64(subkeySaltByteCount)
                while true {
                    let lengthData: Data
                    do {
                        lengthData = try Self.readExact(from: handle, sourceURL: sourceURL, at: cursor, byteCount: 4)
                    } catch {
                        // The walk reached a boundary it could not read: the
                        // blob ends without a footer marker (truncated file)
                        // or a cloud placeholder stalled past the timeout.
                        // Keep the chunks found so far; reads into the
                        // missing tail fail there instead of at open time.
                        break
                    }
                    let length = lengthData.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                    if length == streamingFooterMarker {
                        if format == .v6 {
                            var footerCursor = cursor + 4
                            footer = try readStreamingFooter(
                                read: { byteCount in
                                    defer { footerCursor += UInt64(byteCount) }
                                    return try Self.readExact(from: handle, sourceURL: sourceURL, at: footerCursor, byteCount: byteCount)
                                },
                                format: format,
                                key: decryptionKey,
                                purpose: purpose
                            )
                        }
                        break
                    }
                    guard length > UInt32(Self.gcmOverhead), length <= UInt32(streamingChunkSize + 64) else {
                        throw VaultError.cryptoFailed
                    }
                    cipherChunks.append((cursor + 4, length))
                    cursor += 4 + UInt64(length)
                }
                guard !cipherChunks.isEmpty else { throw VaultError.unreadableFile(sourceURL) }

                let plaintextLengths: [Int]
                if format == .v6 {
                    let fullChunkBytes = UInt64(cipherChunks.count - 1) * UInt64(streamingChunkSize)
                    guard let footer,
                          footer.chunkCount == UInt64(cipherChunks.count),
                          footer.plaintextSize > fullChunkBytes,
                          footer.plaintextSize - fullChunkBytes <= UInt64(streamingChunkSize) else {
                        throw VaultError.cryptoFailed
                    }
                    plaintextLengths = Array(repeating: streamingChunkSize, count: cipherChunks.count - 1)
                        + [Int(footer.plaintextSize - fullChunkBytes)]
                } else {
                    plaintextLengths = cipherChunks.map { Int($0.length) - Self.gcmOverhead }
                }

                var built: [ChunkInfo] = []
                var plaintextCursor: UInt64 = 0
                for (chunk, plaintextLength) in zip(cipherChunks, plaintextLengths) {
                    built.append(ChunkInfo(
                        ciphertextOffset: chunk.offset,
                        cipherLength: chunk.length,
                        plaintextLength: plaintextLength,
                        plaintextOffset: plaintextCursor
                    ))
                    plaintextCursor += UInt64(plaintextLength)
                }

                self.sourceURL = sourceURL
                self.handle = handle
                self.format = format
                self.decryptionKey = decryptionKey
                self.purpose = purpose
                self.chunks = built
                self.totalPlaintextSize = plaintextCursor
            } catch {
                try? handle.close()
                throw error
            }
        }

        deinit { try? handle.close() }

        /// Retries `attempt` until it yields exactly `byteCount` bytes, for
        /// as long as `sourceIsMaterializing` says the missing bytes are
        /// still expected (an iCloud Drive placeholder whose download is
        /// pending or in flight). A fully materialized source fails
        /// immediately — a short read there is real truncation, not a
        /// pending download — and so does a source that makes no progress
        /// within `timeout` seconds. Injectable `sleep`/`now` exist for
        /// tests.
        static func tolerantRead(
            byteCount: Int,
            // How long a single read may keep waiting for iCloud to deliver
            // the bytes it needs before surfacing an error to the player.
            timeout: TimeInterval = 90,
            pollInterval: TimeInterval = 0.25,
            attempt: () throws -> Data,
            sourceIsMaterializing: () -> Bool,
            nudgeDownload: () -> Void,
            sleep: (TimeInterval) -> Void = Thread.sleep(forTimeInterval:),
            now: () -> Date = Date.init
        ) throws -> Data {
            let deadline = now().addingTimeInterval(timeout)
            while true {
                let isMaterializing = sourceIsMaterializing()
                do {
                    let data = try attempt()
                    if data.count == byteCount { return data }
                } catch {
                    if !isMaterializing { throw error }
                }
                guard isMaterializing, now() < deadline else {
                    throw VaultError.cryptoFailed
                }
                nudgeDownload()
                sleep(pollInterval)
            }
        }

        private static func readExact(
            from handle: FileHandle,
            sourceURL: URL,
            at offset: UInt64,
            byteCount: Int
        ) throws -> Data {
            try tolerantRead(
                byteCount: byteCount,
                attempt: {
                    try handle.seek(toOffset: offset)
                    return try handle.read(upToCount: byteCount) ?? Data()
                },
                sourceIsMaterializing: { iCloudMaterializationPending(at: sourceURL) },
                nudgeDownload: { nudgeICloudDownloadIfStalled(at: sourceURL) }
            )
        }

        /// True while the system still expects to deliver missing bytes for
        /// `url` — a placeholder that has not finished (or started)
        /// downloading. False for plain local files and fully downloaded
        /// blobs, so truncated files never wait.
        private static func iCloudMaterializationPending(at url: URL) -> Bool {
            let values = try? url.resourceValues(forKeys: [
                .isUbiquitousItemKey,
                .ubiquitousItemIsDownloadingKey,
                .ubiquitousItemDownloadingStatusKey
            ])
            guard let values, values.isUbiquitousItem == true else { return false }
            return values.ubiquitousItemDownloadingStatus == .notDownloaded
                || values.ubiquitousItemIsDownloading == true
        }

        private static func nudgeICloudDownloadIfStalled(at url: URL) {
            let values = try? url.resourceValues(forKeys: [.isUbiquitousItemKey, .ubiquitousItemIsDownloadingKey])
            guard values?.isUbiquitousItem == true else { return }
            if values?.ubiquitousItemIsDownloading == false {
                try? FileManager.default.startDownloadingUbiquitousItem(at: url)
            }
        }

        /// Decrypts and returns exactly the requested plaintext byte range.
        /// Not safe to call concurrently from multiple threads (callers are
        /// expected to serialize access, e.g. via a single dispatch queue).
        func read(range: Range<UInt64>) throws -> Data {
            let clampedEnd = min(range.upperBound, totalPlaintextSize)
            guard range.lowerBound < clampedEnd,
                  let startIndex = chunkIndex(containing: range.lowerBound),
                  let endIndex = chunkIndex(containing: clampedEnd - 1) else {
                return Data()
            }
            var result = Data()
            result.reserveCapacity(Int(clampedEnd - range.lowerBound))
            for index in startIndex...endIndex {
                let info = chunks[index]
                // Pool drain per chunk — see encryptFile. A wide range would
                // otherwise pin every chunk it covers.
                let plaintext: Data = try autoreleasepool {
                    let ciphertext = try Self.readExact(
                        from: handle,
                        sourceURL: sourceURL,
                        at: info.ciphertextOffset,
                        byteCount: Int(info.cipherLength)
                    )
                    return try openStreamingChunk(
                        ciphertext,
                        format: format,
                        key: decryptionKey,
                        purpose: purpose,
                        index: UInt64(index)
                    )
                }
                guard plaintext.count == info.plaintextLength else { throw VaultError.cryptoFailed }
                let chunkStart = info.plaintextOffset
                let chunkEnd = chunkStart + UInt64(info.plaintextLength)
                let sliceStart = Int(max(range.lowerBound, chunkStart) - chunkStart)
                let sliceEnd = Int(min(clampedEnd, chunkEnd) - chunkStart)
                result.append(plaintext[sliceStart..<sliceEnd])
            }
            return result
        }

        private func chunkIndex(containing plaintextOffset: UInt64) -> Int? {
            var lo = 0, hi = chunks.count - 1
            while lo <= hi {
                let mid = (lo + hi) / 2
                let info = chunks[mid]
                let end = info.plaintextOffset + UInt64(info.plaintextLength)
                if plaintextOffset < info.plaintextOffset { hi = mid - 1 }
                else if plaintextOffset >= end { lo = mid + 1 }
                else { return mid }
            }
            return nil
        }
    }
}
