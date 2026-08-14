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
    private static let streamingBlobMagicV3 = Data([0x56, 0x4C, 0x54, 0x33]) // VLT3
    private static let streamingBlobMagicV4 = Data([0x56, 0x4C, 0x54, 0x34]) // VLT4
    private static let streamingBlobMagicV5 = Data([0x56, 0x4C, 0x54, 0x35]) // VLT5
    private static let streamingChunkSize = 4 * 1024 * 1024
    private static let streamingFooterMarker = UInt32.max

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
            throw VaultError.invalidPassphrase
        }
    }

    static func encryptBlob(
        _ data: Data,
        key: SymmetricKey,
        purpose: String,
        attemptCompression: Bool = true
    ) throws -> Data {
        let compressed = attemptCompression ? compress(data) : nil
        let useCompression = compressed != nil && compressed!.count < data.count
        var envelope = blobMagic
        envelope.append(useCompression ? 1 : 0)
        var originalSize = UInt64(data.count).bigEndian
        withUnsafeBytes(of: &originalSize) { envelope.append(contentsOf: $0) }
        envelope.append(useCompression ? compressed! : data)
        return try encrypt(envelope, key: key, purpose: purpose)
    }

    static func decryptBlob(_ encrypted: Data, key: SymmetricKey, purpose: String) throws -> Data {
        let envelope = try decrypt(encrypted, key: key, purpose: purpose)
        guard envelope.count >= 13, envelope.prefix(4) == blobMagic else {
            return envelope // Version 1 blobs were encrypted without a compression envelope.
        }
        let compressed = envelope[4] == 1
        let sizeBytes = envelope[5..<13]
        let originalSize = sizeBytes.reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard originalSize <= UInt64(Int.max), originalSize <= 8 * 1024 * 1024 * 1024 else {
            throw VaultError.invalidVaultConfig
        }
        let payload = Data(envelope.dropFirst(13))
        guard compressed else {
            guard payload.count == Int(originalSize) else { throw VaultError.cryptoFailed }
            return payload
        }
        return try decompress(payload, originalSize: Int(originalSize))
    }

    static func encryptFile(at sourceURL: URL, to destinationURL: URL, key: SymmetricKey, purpose: String) throws -> Int64 {
        let temporaryURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).partial-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: temporaryURL.path, contents: nil)
        let input = try FileHandle(forReadingFrom: sourceURL)
        let output = try FileHandle(forWritingTo: temporaryURL)
        do {
            let salt = try randomData(byteCount: subkeySaltByteCount)
            let fileKey = purposeDerivedKey(from: key, salt: salt, purpose: purpose, format: "stream-v5")
            try output.write(contentsOf: streamingBlobMagicV5)
            try output.write(contentsOf: salt)
            var index: UInt64 = 0
            var totalPlaintextBytes: UInt64 = 0
            var plaintextHasher = SHA256()
            while let chunk = try input.read(upToCount: streamingChunkSize), !chunk.isEmpty {
                plaintextHasher.update(data: chunk)
                totalPlaintextBytes += UInt64(chunk.count)
                let box = try AES.GCM.seal(
                    chunk,
                    using: fileKey,
                    authenticating: Data("\(purpose):v5:chunk:\(index)".utf8)
                )
                guard let combined = box.combined, combined.count <= Int(UInt32.max) else { throw VaultError.cryptoFailed }
                var length = UInt32(combined.count).bigEndian
                try withUnsafeBytes(of: &length) { try output.write(contentsOf: Data($0)) }
                try output.write(contentsOf: combined)
                index += 1
            }
            var footer = Data()
            var chunkCount = index.bigEndian
            var plaintextSize = totalPlaintextBytes.bigEndian
            withUnsafeBytes(of: &chunkCount) { footer.append(contentsOf: $0) }
            withUnsafeBytes(of: &plaintextSize) { footer.append(contentsOf: $0) }
            footer.append(contentsOf: plaintextHasher.finalize())
            let footerBox = try AES.GCM.seal(
                footer,
                using: fileKey,
                authenticating: Data("\(purpose):v5:footer".utf8)
            )
            guard let combinedFooter = footerBox.combined,
                  combinedFooter.count <= Int(UInt32.max) else { throw VaultError.cryptoFailed }
            var footerMarker = streamingFooterMarker.bigEndian
            var footerLength = UInt32(combinedFooter.count).bigEndian
            try withUnsafeBytes(of: &footerMarker) { try output.write(contentsOf: Data($0)) }
            try withUnsafeBytes(of: &footerLength) { try output.write(contentsOf: Data($0)) }
            try output.write(contentsOf: combinedFooter)
            try input.close()
            try output.synchronize()
            try output.close()
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: temporaryURL.path)
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: temporaryURL)
            } else {
                try FileManager.default.moveItem(at: temporaryURL, to: destinationURL)
            }
            return (try destinationURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? 0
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
        guard let magic = try? handle.read(upToCount: 4) else { return false }
        return magic == streamingBlobMagicV3 || magic == streamingBlobMagicV4 || magic == streamingBlobMagicV5
    }

    static func decryptFile(at sourceURL: URL, to destinationURL: URL, key: SymmetricKey, purpose: String) throws {
        let input = try FileHandle(forReadingFrom: sourceURL)
        defer { try? input.close() }
        let magic = try input.read(upToCount: 4)
        guard magic == streamingBlobMagicV3 || magic == streamingBlobMagicV4 || magic == streamingBlobMagicV5 else {
            throw VaultError.invalidVaultConfig
        }
        let isV5 = magic == streamingBlobMagicV5
        let requiresFooter = magic == streamingBlobMagicV4 || isV5
        let decryptionKey: SymmetricKey
        if isV5 {
            guard let salt = try input.read(upToCount: subkeySaltByteCount),
                  salt.count == subkeySaltByteCount else { throw VaultError.cryptoFailed }
            decryptionKey = purposeDerivedKey(from: key, salt: salt, purpose: purpose, format: "stream-v5")
        } else {
            decryptionKey = key
        }
        let temporaryURL = destinationURL.deletingLastPathComponent()
            .appendingPathComponent(".\(destinationURL.lastPathComponent).partial-\(UUID().uuidString)")
        FileManager.default.createFile(atPath: temporaryURL.path, contents: nil)
        let output = try FileHandle(forWritingTo: temporaryURL)
        do {
            var index: UInt64 = 0
            var totalPlaintextBytes: UInt64 = 0
            var plaintextHasher = SHA256()
            var verifiedFooter = !requiresFooter
            while true {
                guard let lengthData = try input.read(upToCount: 4), !lengthData.isEmpty else { break }
                guard lengthData.count == 4 else { throw VaultError.cryptoFailed }
                let length = lengthData.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                if requiresFooter, length == streamingFooterMarker {
                    guard let footerLengthData = try input.read(upToCount: 4), footerLengthData.count == 4 else {
                        throw VaultError.cryptoFailed
                    }
                    let footerLength = footerLengthData.reduce(UInt32(0)) { ($0 << 8) | UInt32($1) }
                    guard footerLength >= 28, footerLength <= 256,
                          let encryptedFooter = try input.read(upToCount: Int(footerLength)),
                          encryptedFooter.count == Int(footerLength) else { throw VaultError.cryptoFailed }
                    let footerBox = try AES.GCM.SealedBox(combined: encryptedFooter)
                    let footer = try AES.GCM.open(
                        footerBox,
                        using: decryptionKey,
                        authenticating: Data(isV5 ? "\(purpose):v5:footer".utf8 : "\(purpose):footer".utf8)
                    )
                    guard footer.count == 48 else { throw VaultError.cryptoFailed }
                    let expectedChunkCount = footer[0..<8].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                    let expectedPlaintextSize = footer[8..<16].reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
                    let expectedDigest = Data(footer[16..<48])
                    let actualDigest = Data(plaintextHasher.finalize())
                    let trailingData = try input.read(upToCount: 1)
                    guard expectedChunkCount == index,
                          expectedPlaintextSize == totalPlaintextBytes,
                          expectedDigest == actualDigest,
                          trailingData == nil || trailingData?.isEmpty == true else {
                        throw VaultError.cryptoFailed
                    }
                    verifiedFooter = true
                    break
                }
                guard length >= 28, length <= UInt32(streamingChunkSize + 64),
                      let encrypted = try input.read(upToCount: Int(length)), encrypted.count == Int(length) else { throw VaultError.cryptoFailed }
                let box = try AES.GCM.SealedBox(combined: encrypted)
                let chunkPurpose = isV5 ? "\(purpose):v5:chunk:\(index)" : "\(purpose):chunk:\(index)"
                let plaintext = try AES.GCM.open(
                    box,
                    using: decryptionKey,
                    authenticating: Data(chunkPurpose.utf8)
                )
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
        while let chunk = try handle.read(upToCount: 4 * 1024 * 1024), !chunk.isEmpty { hasher.update(data: chunk) }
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

    private static func compress(_ data: Data) -> Data? {
        guard !data.isEmpty else { return Data() }
        guard data.count <= 64 * 1024 * 1024 else { return nil }
        let capacity = data.count + max(256, data.count / 16)
        var output = Data(count: capacity)
        let written = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                compression_encode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!, capacity,
                    source.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, COMPRESSION_LZFSE
                )
            }
        }
        guard written > 0 else { return nil }
        output.removeSubrange(written..<output.count)
        return output
    }

    private static func decompress(_ data: Data, originalSize: Int) throws -> Data {
        guard originalSize > 0 else { return Data() }
        var output = Data(count: originalSize)
        let written = output.withUnsafeMutableBytes { destination in
            data.withUnsafeBytes { source in
                compression_decode_buffer(
                    destination.bindMemory(to: UInt8.self).baseAddress!, originalSize,
                    source.bindMemory(to: UInt8.self).baseAddress!, data.count,
                    nil, COMPRESSION_LZFSE
                )
            }
        }
        guard written == originalSize else { throw VaultError.cryptoFailed }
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
