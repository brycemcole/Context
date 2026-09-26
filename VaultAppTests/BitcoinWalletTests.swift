import XCTest
@testable import VaultApp

final class BitcoinWalletTests: XCTestCase {
    func testNormalizesWhitespaceAndRejectsBadWordCounts() {
        XCTAssertEqual(
            BitcoinWalletService.normalizeMnemonic("Abandon  ability,ABLE"),
            ["abandon", "ability", "able"]
        )
        XCTAssertThrowsError(
            try BitcoinWalletService.makeDocument(
                mnemonic: "abandon ability able",
                passphrase: nil,
                label: "Test"
            )
        ) { error in
            guard case BitcoinWalletService.ImportError.invalidWordCount(3) = error else {
                return XCTFail("Expected invalid word count, got \(error)")
            }
        }
    }

    func testKnownMnemonicRoundTripsIntoAnEncryptedWalletEntry() throws {
        let mnemonic = "abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon abandon about"
        let document = try BitcoinWalletService.makeDocument(
            mnemonic: mnemonic,
            passphrase: "  trezor  ",
            label: "Cold Storage"
        )
        XCTAssertEqual(document.wordCount, 12)
        XCTAssertEqual(document.passphrase, "  trezor  ")
        XCTAssertEqual(document.scriptType, "bip84")

        let payload = try BitcoinWalletService.makeImportPayload(from: document)
        XCTAssertEqual(payload.kind, .wallet)
        XCTAssertEqual(payload.contentType, .contextBitcoinWallet)
        XCTAssertEqual(payload.displayTitle, "Cold Storage")

        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("BitcoinWalletTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        var manifest = try VaultStore.createVault(in: root, passphrase: "123456")
        let unlocked = try VaultStore.unlockVault(in: root, passphrase: "123456")
        manifest = try VaultStore.importPayloads(
            [payload],
            folderURL: root,
            key: unlocked.1,
            currentManifest: manifest
        )

        let entry = try XCTUnwrap(manifest.entries.first)
        XCTAssertTrue(entry.isBitcoinWallet)
        XCTAssertEqual(entry.kind, .wallet)
        XCTAssertEqual(entry.linkTitle, "Cold Storage")
        XCTAssertFalse(VaultOCRService.supports(entry.contentType))

        let restored = try BitcoinWalletService.loadDocument(
            from: try VaultStore.decryptEntry(entry, folderURL: root, key: unlocked.1)
        )
        XCTAssertEqual(restored.normalizedMnemonic, mnemonic)
        XCTAssertEqual(restored.passphrase, "  trezor  ")
    }

    func testWatchOnlyDocumentsForEthereumXRPAndLitecoin() throws {
        let ethAddr = "0xba82eed041abc2dc364f32c7dc7309ca8857a3e0"
        let ethDoc = try BitcoinWalletService.makeWatchOnlyDocument(
            address: ethAddr,
            network: .ethereum,
            label: "Primary ETH"
        )
        XCTAssertTrue(ethDoc.isWatchOnly)
        XCTAssertEqual(ethDoc.network, "ethereum")
        XCTAssertEqual(ethDoc.address, ethAddr)
        XCTAssertEqual(ethDoc.displaySubtitle, "Ethereum watch-only address")

        let xrpAddr = "rBTwLga3i2gz3doX6Gva3MgEV8ZCD8jjah"
        let xrpDoc = try BitcoinWalletService.makeWatchOnlyDocument(
            address: xrpAddr,
            network: .xrp,
            label: "XRP Account"
        )
        XCTAssertTrue(xrpDoc.isWatchOnly)
        XCTAssertEqual(xrpDoc.network, "xrp")
        XCTAssertEqual(xrpDoc.currencySymbol, "XRP")

        let ltcAddr = "LiEz1Ey4oLCiTtHibt51C2xBwAcheDV5MQ"
        let ltcDoc = try BitcoinWalletService.makeWatchOnlyDocument(
            address: ltcAddr,
            network: .litecoin,
            label: "Litecoin Stash"
        )
        XCTAssertTrue(ltcDoc.isWatchOnly)
        XCTAssertEqual(ltcDoc.network, "litecoin")
        XCTAssertEqual(ltcDoc.currencySymbol, "LTC")

        let uniDoc = try BitcoinWalletService.makeWatchOnlyDocument(
            address: ethAddr,
            network: .uniswap,
            label: "Uniswap Bag"
        )
        XCTAssertTrue(uniDoc.isWatchOnly)
        XCTAssertEqual(uniDoc.currencySymbol, "UNI")

        XCTAssertFalse(BitcoinWalletService.isValidAddress("not_an_address", for: .ethereum))
        XCTAssertFalse(BitcoinWalletService.isValidAddress("0x123", for: .ethereum))
        XCTAssertFalse(BitcoinWalletService.isValidAddress("0xba82eed041abc2dc364f32c7dc7309ca8857a3e0", for: .xrp))
    }

    func testParseHexWei() {
        XCTAssertEqual(BitcoinWalletService.parseHexWei("0x0"), 0.0)
        XCTAssertEqual(BitcoinWalletService.parseHexWei("0xde0b6b3a7640000"), 1.0)
    }

    func testUSDPriceRejectsInvalidQuotes() throws {
        XCTAssertEqual(try BitcoinWalletService.decodeUSDPrice(Data(#"{"data":{"amount":"65000.25","base":"BTC","currency":"USD"}}"#.utf8)), 65000.25)
        for amount in ["0", "-1", "NaN", "Infinity", "invalid"] {
            let json = "{\"data\":{\"amount\":\"\(amount)\",\"base\":\"BTC\",\"currency\":\"USD\"}}"
            XCTAssertThrowsError(try BitcoinWalletService.decodeUSDPrice(Data(json.utf8)))
        }
        XCTAssertThrowsError(try BitcoinWalletService.decodeUSDPrice(Data(#"{"data":{"amount":"65000","base":"BTC","currency":"EUR"}}"#.utf8)))
    }

    func testSearchRecognizesWalletKindTokens() {
        XCTAssertEqual(VaultSearchQuery.parse("kind:bitcoin").kinds, [.wallet])
        XCTAssertEqual(VaultSearchQuery.parse("type:seed").kinds, [.wallet])
    }
}
