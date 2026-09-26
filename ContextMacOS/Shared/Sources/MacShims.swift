import Foundation
import UniformTypeIdentifiers

// The macOS companion reuses the iOS vault's real VaultModels and VaultCrypto
// sources so it can open the exact same encrypted folders. Those sources
// reference a few types that live in iOS-only files, so we furnish
// lightweight macOS equivalents here.

struct VaultImageFingerprint: Codable, Equatable, Hashable, Sendable {
    let differenceHash: String
    let averageRed: UInt8
    let averageGreen: UInt8
    let averageBlue: UInt8
    let pixelWidth: Int
    let pixelHeight: Int
}

extension UTType {
    static let contextSocialPost = UTType(
        exportedAs: "com.bryce.context.social-post",
        conformingTo: .archive
    )
    static let contextBitcoinWallet = UTType(
        exportedAs: "com.bryce.context.bitcoin-wallet",
        conformingTo: .json
    )
    static let contextNote = UTType(
        exportedAs: "com.bryce.context.note",
        conformingTo: .text
    )
    static let contextPage = UTType(
        exportedAs: "com.bryce.context.page",
        conformingTo: .archive
    )
}

enum SocialPostArchiveService {
    static let fileExtension = "contextpost"
}

enum BitcoinWalletService {
    static let fileExtension = "ctxbtc"
}

enum VaultNoteService {
    static let fileExtension = "contextnote"
}

enum WebPageArchiveService {
    static let fileExtension = "contextpage"
}
