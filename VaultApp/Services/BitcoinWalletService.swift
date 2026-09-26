import BitcoinDevKit
import Foundation
import UniformTypeIdentifiers

extension UTType {
    static let contextBitcoinWallet = UTType(
        exportedAs: "com.bryce.context.bitcoin-wallet",
        conformingTo: .json
    )
}

enum BitcoinWalletService {
    static let fileExtension = "ctxbtc"
    static let documentVersion = 1
    static let defaultLookahead: UInt32 = 50

    enum CryptoNetwork: String, CaseIterable, Identifiable, Codable, Sendable {
        case bitcoin = "bitcoin"
        case ethereum = "ethereum"
        case xrp = "xrp"
        case litecoin = "litecoin"
        case uniswap = "uniswap"

        var id: String { rawValue }

        var displayName: String {
            switch self {
            case .bitcoin: "Bitcoin"
            case .ethereum: "Ethereum"
            case .xrp: "XRP"
            case .litecoin: "Litecoin"
            case .uniswap: "Uniswap"
            }
        }

        var symbol: String {
            switch self {
            case .bitcoin: "BTC"
            case .ethereum: "ETH"
            case .xrp: "XRP"
            case .litecoin: "LTC"
            case .uniswap: "UNI"
            }
        }

        var systemImage: String {
            switch self {
            case .bitcoin: "bitcoinsign.circle.fill"
            case .ethereum: "diamond.fill"
            case .xrp: "xmark.circle.fill"
            case .litecoin: "l.circle.fill"
            case .uniswap: "sparkles"
            }
        }

        var addressPlaceholder: String {
            switch self {
            case .bitcoin: "bc1q..., 1..., or 3..."
            case .ethereum: "0x..."
            case .xrp: "r..."
            case .litecoin: "L..., M..., or ltc1..."
            case .uniswap: "0x... (Ethereum address)"
            }
        }
    }

    static func walletDirectory(for walletID: UUID) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("BitcoinWallets", isDirectory: true)
            .appendingPathComponent(walletID.uuidString, isDirectory: true)
    }

    static func snapshotURL(for walletID: UUID) -> URL {
        walletDirectory(for: walletID).appendingPathComponent("snapshot.json")
    }

    static func loadSnapshot(for walletID: UUID) -> BitcoinWalletSnapshot? {
        guard let data = try? Data(contentsOf: snapshotURL(for: walletID)) else { return nil }
        return try? JSONDecoder().decode(BitcoinWalletSnapshot.self, from: data)
    }

    struct Document: Codable, Equatable, Sendable {
        var version: Int
        var network: String
        var scriptType: String
        var wordCount: Int
        var mnemonic: String
        var passphrase: String?
        var address: String?
        var label: String
        var createdAt: Date

        var isWatchOnly: Bool {
            address != nil && !address!.isEmpty
        }

        var networkKind: CryptoNetwork {
            CryptoNetwork(rawValue: network.lowercased()) ?? .bitcoin
        }

        var currencySymbol: String {
            networkKind.symbol
        }

        var displaySubtitle: String {
            if isWatchOnly {
                return "\(networkKind.displayName) watch-only address"
            }
            return "\(wordCount)-word BIP84 wallet"
        }

        var normalizedMnemonic: String {
            mnemonic
                .split { $0.isWhitespace || $0 == "," || $0 == "\n" }
                .joined(separator: " ")
        }
    }

    enum ImportError: LocalizedError {
        case unsupportedWallet
        case empty
        case invalidAddress(String)
        case invalidWordCount(Int)
        case invalidMnemonic

        var errorDescription: String? {
            switch self {
            case .unsupportedWallet:
                "This wallet requires a supported Bitcoin mainnet BIP84 derivation."
            case .empty:
                "Enter a BIP39 seed phrase."
            case .invalidAddress(let net):
                "Enter a valid public address for \(net)."
            case .invalidWordCount(let count):
                "Use 12, 15, 18, 21, or 24 words. This phrase has \(count)."
            case .invalidMnemonic:
                "That seed phrase is not a valid BIP39 mnemonic."
            }
        }
    }

    static func decodeUSDPrice(_ data: Data) throws -> Double {
        struct Response: Decodable {
            struct Quote: Decodable {
                let amount: String
                let base: String
                let currency: String
            }
            let data: Quote
        }
        let quote = try JSONDecoder().decode(Response.self, from: data).data
        guard quote.currency == "USD",
              let price = Double(quote.amount), price.isFinite, price > 0 else {
            throw URLError(.cannotParseResponse)
        }
        return price
    }

    static func fetchUSDPrice(for currency: String = "BTC") async throws -> Double {
        let pair = "\(currency.uppercased())-USD"
        guard let url = URL(string: "https://api.coinbase.com/v2/prices/\(pair)/spot") else {
            throw URLError(.badURL)
        }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 15))
        guard let response = response as? HTTPURLResponse, response.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        return try decodeUSDPrice(data)
    }

    static func isValidAddress(_ address: String, for network: CryptoNetwork) -> Bool {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        switch network {
        case .ethereum, .uniswap:
            guard trimmed.hasPrefix("0x") || trimmed.hasPrefix("0X") else { return false }
            let hex = String(trimmed.dropFirst(2))
            guard hex.count == 40 else { return false }
            return hex.allSatisfy { $0.isHexDigit }
        case .xrp:
            guard trimmed.hasPrefix("r") else { return false }
            guard trimmed.count >= 25 && trimmed.count <= 35 else { return false }
            let base58Alphabet = Set("rpshnaf39wBUDNEGHJKLM4PQRST7VWXYZ2bcdeCg65jkm8oFqi1tuvAxyz")
            return trimmed.allSatisfy { base58Alphabet.contains($0) }
        case .litecoin:
            guard trimmed.hasPrefix("L") || trimmed.hasPrefix("M") || trimmed.lowercased().hasPrefix("ltc1") else {
                return false
            }
            return trimmed.count >= 26 && trimmed.count <= 64
        case .bitcoin:
            guard trimmed.hasPrefix("1") || trimmed.hasPrefix("3") || trimmed.lowercased().hasPrefix("bc1") else {
                return false
            }
            return trimmed.count >= 26 && trimmed.count <= 62
        }
    }

    static func makeWatchOnlyDocument(
        address rawAddress: String,
        network: CryptoNetwork,
        label: String
    ) throws -> Document {
        let trimmedAddress = rawAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedAddress.isEmpty else { throw ImportError.empty }
        guard isValidAddress(trimmedAddress, for: network) else {
            throw ImportError.invalidAddress(network.displayName)
        }
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalLabel = trimmedLabel.isEmpty ? "\(network.displayName) Wallet" : trimmedLabel
        return Document(
            version: documentVersion,
            network: network.rawValue,
            scriptType: "address",
            wordCount: 0,
            mnemonic: "",
            passphrase: nil,
            address: trimmedAddress,
            label: finalLabel,
            createdAt: Date()
        )
    }

    static func fetchETHBalance(address: String) async throws -> Double {
        let url = URL(string: "https://ethereum-rpc.publicnode.com")!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "eth_getBalance",
            "params": [address, "latest"]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hexResult = json["result"] as? String else {
            throw URLError(.cannotParseResponse)
        }
        return parseHexWei(hexResult)
    }

    static func fetchUNIBalance(address: String) async throws -> Double {
        let cleanAddress = address.lowercased().replacingOccurrences(of: "0x", with: "")
        let padded = String(repeating: "0", count: max(0, 64 - cleanAddress.count)) + cleanAddress
        let dataParam = "0x70a08231" + padded

        let url = URL(string: "https://ethereum-rpc.publicnode.com")!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "jsonrpc": "2.0",
            "id": 1,
            "method": "eth_call",
            "params": [
                [
                    "to": "0x1f9840a85d5af5bf1d1762f925bdaddc4201f984",
                    "data": dataParam
                ],
                "latest"
            ]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let hexResult = json["result"] as? String else {
            throw URLError(.cannotParseResponse)
        }
        return parseHexWei(hexResult)
    }

    static func fetchXRPBalance(address: String) async throws -> Double {
        let url = URL(string: "https://s1.ripple.com:51234/")!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let payload: [String: Any] = [
            "method": "account_info",
            "params": [["account": address, "ledger_index": "validated"]]
        ]
        request.httpBody = try JSONSerialization.data(withJSONObject: payload)
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        guard let json = try JSONSerialization.jsonObject(with: data) as? [String: Any],
              let result = json["result"] as? [String: Any] else {
            throw URLError(.cannotParseResponse)
        }
        if let err = result["error"] as? String, err == "actNotFound" {
            return 0.0
        }
        if let dataObj = result["account_data"] as? [String: Any],
           let balStr = dataObj["Balance"] as? String,
           let drops = Double(balStr) {
            return drops / 1_000_000
        }
        return 0.0
    }

    static func fetchLTCBalance(address: String) async throws -> Double {
        guard let url = URL(string: "https://litecoinspace.org/api/address/\(address)") else {
            throw URLError(.badURL)
        }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 15))
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        struct EsploraAddressStats: Decodable {
            struct Stats: Decodable {
                let funded_txo_sum: Int64
                let spent_txo_sum: Int64
            }
            let chain_stats: Stats
            let mempool_stats: Stats
        }
        let stats = try JSONDecoder().decode(EsploraAddressStats.self, from: data)
        let net = (stats.chain_stats.funded_txo_sum - stats.chain_stats.spent_txo_sum) +
                  (stats.mempool_stats.funded_txo_sum - stats.mempool_stats.spent_txo_sum)
        return Double(max(0, net)) / 100_000_000
    }

    static func fetchBTCAddressBalance(address: String) async throws -> Double {
        guard let url = URL(string: "https://mempool.space/api/address/\(address)") else {
            throw URLError(.badURL)
        }
        let (data, response) = try await URLSession.shared.data(for: URLRequest(url: url, timeoutInterval: 15))
        guard let httpResponse = response as? HTTPURLResponse, httpResponse.statusCode == 200 else {
            throw URLError(.badServerResponse)
        }
        struct MempoolAddressStats: Decodable {
            struct Stats: Decodable {
                let funded_txo_sum: Int64
                let spent_txo_sum: Int64
            }
            let chain_stats: Stats
            let mempool_stats: Stats
        }
        let stats = try JSONDecoder().decode(MempoolAddressStats.self, from: data)
        let net = (stats.chain_stats.funded_txo_sum - stats.chain_stats.spent_txo_sum) +
                  (stats.mempool_stats.funded_txo_sum - stats.mempool_stats.spent_txo_sum)
        return Double(max(0, net)) / 100_000_000
    }

    static func parseHexWei(_ hex: String) -> Double {
        let clean = hex.hasPrefix("0x") || hex.hasPrefix("0X") ? String(hex.dropFirst(2)) : hex
        guard !clean.isEmpty else { return 0.0 }
        var acc: Double = 0
        for char in clean {
            if let digit = Int(String(char), radix: 16) {
                acc = acc * 16 + Double(digit)
            }
        }
        return acc / 1e18
    }

    static func normalizeMnemonic(_ raw: String) -> [String] {
        raw
            .lowercased()
            .split { $0.isWhitespace || $0 == "," || $0 == ";" || $0 == "\n" }
            .map(String.init)
            .filter { !$0.isEmpty }
    }

    static func makeDocument(
        mnemonic rawMnemonic: String,
        passphrase: String?,
        label: String
    ) throws -> Document {
        let words = normalizeMnemonic(rawMnemonic)
        guard !words.isEmpty else { throw ImportError.empty }
        guard [12, 15, 18, 21, 24].contains(words.count) else {
            throw ImportError.invalidWordCount(words.count)
        }
        let joined = words.joined(separator: " ")
        do {
            _ = try Mnemonic.fromString(mnemonic: joined)
        } catch {
            throw ImportError.invalidMnemonic
        }
        let trimmedLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPassphrase = passphrase
        return Document(
            version: documentVersion,
            network: "bitcoin",
            scriptType: "bip84",
            wordCount: words.count,
            mnemonic: joined,
            passphrase: (trimmedPassphrase?.isEmpty == false) ? trimmedPassphrase : nil,
            address: nil,
            label: trimmedLabel.isEmpty ? "Bitcoin Wallet" : trimmedLabel,
            createdAt: Date()
        )
    }

    static func makeImportPayload(from document: Document) throws -> ImportPayload {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(document)
        return ImportPayload(
            data: data,
            originalName: "\(document.label).\(fileExtension)",
            contentType: .contextBitcoinWallet,
            kind: .wallet,
            capturedAt: document.createdAt,
            sourceApplication: "Context",
            displayTitle: document.label,
            displaySubtitle: document.displaySubtitle
        )
    }

    static func loadDocument(from data: Data) throws -> Document {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(Document.self, from: data)
    }

    static func loadDocument(at url: URL) throws -> Document {
        try loadDocument(from: Data(contentsOf: url))
    }
}
