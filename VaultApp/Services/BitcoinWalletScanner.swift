import BitcoinDevKit
import Foundation

struct BitcoinWalletSnapshot: Codable, Equatable, Sendable {
    var totalSats: UInt64?
    var confirmedSats: UInt64?
    var pendingSats: UInt64?
    var receiveAddress: String
    var transactions: [BitcoinWalletTransaction]?
    var lastUpdated: Date
    var balance: Double?
    var currency: String?

    var totalBTC: Double {
        if let balance { return balance }
        return Double(totalSats ?? 0) / 100_000_000
    }

    var displayAmount: String {
        let sym = currency ?? "BTC"
        let val = balance ?? totalBTC
        let maxDecimals = (sym == "BTC" || sym == "ETH") ? 8 : (sym == "UNI" || sym == "LTC" ? 6 : 4)
        return "\(val.formatted(.number.precision(.fractionLength(0...maxDecimals)))) \(sym)"
    }

    init(
        totalSats: UInt64? = nil,
        confirmedSats: UInt64? = nil,
        pendingSats: UInt64? = nil,
        receiveAddress: String,
        transactions: [BitcoinWalletTransaction]? = nil,
        lastUpdated: Date,
        balance: Double? = nil,
        currency: String? = nil
    ) {
        self.totalSats = totalSats
        self.confirmedSats = confirmedSats
        self.pendingSats = pendingSats
        self.receiveAddress = receiveAddress
        self.transactions = transactions
        self.lastUpdated = lastUpdated
        self.balance = balance
        self.currency = currency
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        totalSats = try container.decodeIfPresent(UInt64.self, forKey: .totalSats)
        confirmedSats = try container.decodeIfPresent(UInt64.self, forKey: .confirmedSats)
        pendingSats = try container.decodeIfPresent(UInt64.self, forKey: .pendingSats)
        receiveAddress = try container.decodeIfPresent(String.self, forKey: .receiveAddress) ?? ""
        transactions = try container.decodeIfPresent([BitcoinWalletTransaction].self, forKey: .transactions)
        lastUpdated = try container.decodeIfPresent(Date.self, forKey: .lastUpdated) ?? Date()
        balance = try container.decodeIfPresent(Double.self, forKey: .balance)
        currency = try container.decodeIfPresent(String.self, forKey: .currency)
    }
}

struct BitcoinWalletTransaction: Identifiable, Codable, Equatable, Sendable {
    var id: String { txid }
    var txid: String
    var netSats: Int64
    var confirmed: Bool
    var confirmedAt: Date?
    var height: UInt32?
}

@MainActor
final class BitcoinWalletScanner: ObservableObject {
    @Published private(set) var snapshot: BitcoinWalletSnapshot?
    @Published private(set) var status = "Ready to scan Bitcoin peers."
    @Published private(set) var progress: Double?
    @Published private(set) var isScanning = false
    @Published var errorMessage: String?

    @Published private(set) var usdPrice: Double?
    @Published private(set) var priceStatus = "Loading USD price…"
    private var priceTask: Task<Void, Never>?
    private var scanID = UUID()
    private var scanTask: Task<Void, Never>?

    func start(document: BitcoinWalletService.Document, walletID: UUID) {
        guard !isScanning else { return }
        errorMessage = nil
        isScanning = true
        progress = nil
        let id = UUID()
        scanID = id
        snapshot = BitcoinWalletService.loadSnapshot(for: walletID)
        let currency = document.currencySymbol
        priceTask?.cancel()
        priceTask = Task { [weak self] in
            do {
                let price = try await BitcoinWalletService.fetchUSDPrice(for: currency)
                guard !Task.isCancelled else { return }
                self?.usdPrice = price
                self?.priceStatus = ""
            } catch {
                guard !Task.isCancelled else { return }
                self?.priceStatus = "USD price unavailable"
            }
        }
        if document.isWatchOnly {
            status = "Syncing \(document.networkKind.displayName) balance…"
            scanTask = Task { [weak self] in
                await self?.runWatchOnly(document: document, walletID: walletID, id: id)
            }
        } else {
            status = "Connecting to Bitcoin peers…"
            scanTask = Task { [weak self] in
                await self?.run(document: document, walletID: walletID, id: id)
            }
        }
    }

    func stop() {
        scanID = UUID()
        priceTask?.cancel()
        scanTask?.cancel()
        scanTask = nil
        isScanning = false
        progress = nil
        status = "Scan stopped. Displaying last saved balance."
    }

    private func run(document: BitcoinWalletService.Document, walletID: UUID, id: UUID) async {
        defer {
            if scanID == id {
                isScanning = false
                progress = nil
                scanTask = nil
            }
        }
        do {
            guard document.network == "bitcoin", document.scriptType == "bip84" else {
                throw BitcoinWalletService.ImportError.unsupportedWallet
            }
            let persister = try Persister.newSqlite(path: sqlitePath(for: walletID))
            let mnemonic = try Mnemonic.fromString(mnemonic: document.normalizedMnemonic)
            let secret = DescriptorSecretKey(
                networkKind: .main,
                mnemonic: mnemonic,
                password: document.passphrase
            )
            let receive = Descriptor.newBip84(
                secretKey: secret,
                keychainKind: .external,
                networkKind: .main
            )
            let change = Descriptor.newBip84(
                secretKey: secret,
                keychainKind: .internal,
                networkKind: .main
            )
            let wallet: Wallet
            do {
                wallet = try Wallet.load(
                    descriptor: receive,
                    changeDescriptor: change,
                    persister: persister,
                    lookahead: BitcoinWalletService.defaultLookahead
                )
            } catch {
                wallet = try Wallet(
                    descriptor: receive,
                    changeDescriptor: change,
                    network: .bitcoin,
                    persister: persister,
                    lookahead: BitcoinWalletService.defaultLookahead
                )
            }
            _ = wallet.revealAddressesTo(keychain: .external, index: BitcoinWalletService.defaultLookahead)
            _ = wallet.revealAddressesTo(keychain: .internal, index: BitcoinWalletService.defaultLookahead)
            _ = try? wallet.persist(persister: persister)
            status = "Syncing wallet history…"
            let request = try wallet.startFullScan().build()
            let update = try await Task.detached {
                try EsploraClient(url: "https://mempool.space/api").fullScan(
                    request: request,
                    stopGap: UInt64(BitcoinWalletService.defaultLookahead),
                    parallelRequests: 4
                )
            }.value
            guard scanID == id else { return }
            try wallet.applyUpdate(update: update)
            _ = try wallet.persist(persister: persister)
            publish(from: wallet, status: "Wallet synced.")
            if let snapshot {
                try JSONEncoder().encode(snapshot).write(
                    to: BitcoinWalletService.snapshotURL(for: walletID),
                    options: [.atomic, .completeFileProtection]
                )
            }
        } catch is CancellationError {
            guard scanID == id else { return }
            status = snapshot == nil ? "Scan stopped." : status
        } catch {
            guard scanID == id else { return }
            errorMessage = error.localizedDescription
            status = "Couldn’t sync the wallet."
        }
    }

    private func publish(from wallet: Wallet, status: String) {
        let balance = wallet.balance()
        let receive = wallet.peekAddress(keychain: .external, index: 0).address.description
        let transactions = wallet.transactions().map { tx -> BitcoinWalletTransaction in
            let values = wallet.sentAndReceived(tx: tx.transaction)
            let net = Int64(values.received.toSat()) - Int64(values.sent.toSat())
            let confirmed: Bool
            let confirmedAt: Date?
            let height: UInt32?
            switch tx.chainPosition {
            case .confirmed(let confirmation, _):
                confirmed = true
                confirmedAt = Date(timeIntervalSince1970: TimeInterval(confirmation.confirmationTime))
                height = confirmation.blockId.height
            case .unconfirmed:
                confirmed = false
                confirmedAt = nil
                height = nil
            }
            return BitcoinWalletTransaction(
                txid: tx.transaction.computeTxid().description,
                netSats: net,
                confirmed: confirmed,
                confirmedAt: confirmedAt,
                height: height
            )
        }
        .sorted { lhs, rhs in
            switch (lhs.confirmedAt, rhs.confirmedAt) {
            case let (left?, right?):
                return left > right
            case (_?, nil):
                return true
            case (nil, _?):
                return false
            default:
                return lhs.txid > rhs.txid
            }
        }
        snapshot = BitcoinWalletSnapshot(
            totalSats: balance.total.toSat(),
            confirmedSats: balance.confirmed.toSat(),
            pendingSats: balance.trustedPending.toSat() + balance.untrustedPending.toSat(),
            receiveAddress: receive,
            transactions: transactions,
            lastUpdated: Date()
        )
        self.status = status
    }

    private func sqlitePath(for walletID: UUID) -> String {
        let directory = BitcoinWalletService.walletDirectory(for: walletID)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return directory.appendingPathComponent("wallet.sqlite").path
    }

    private func runWatchOnly(document: BitcoinWalletService.Document, walletID: UUID, id: UUID) async {
        defer {
            if scanID == id {
                isScanning = false
                progress = nil
                scanTask = nil
            }
        }
        do {
            guard let address = document.address, !address.isEmpty else {
                throw BitcoinWalletService.ImportError.invalidAddress(document.networkKind.displayName)
            }
            let currency = document.currencySymbol
            let balance: Double
            switch document.networkKind {
            case .ethereum:
                balance = try await BitcoinWalletService.fetchETHBalance(address: address)
            case .uniswap:
                balance = try await BitcoinWalletService.fetchUNIBalance(address: address)
            case .xrp:
                balance = try await BitcoinWalletService.fetchXRPBalance(address: address)
            case .litecoin:
                balance = try await BitcoinWalletService.fetchLTCBalance(address: address)
            case .bitcoin:
                balance = try await BitcoinWalletService.fetchBTCAddressBalance(address: address)
            }
            guard scanID == id else { return }
            let snap = BitcoinWalletSnapshot(
                totalSats: nil,
                confirmedSats: nil,
                pendingSats: nil,
                receiveAddress: address,
                transactions: [],
                lastUpdated: Date(),
                balance: balance,
                currency: currency
            )
            self.snapshot = snap
            self.status = "Updated \(Date().formatted(date: .omitted, time: .shortened))"
            try? JSONEncoder().encode(snap).write(
                to: BitcoinWalletService.snapshotURL(for: walletID),
                options: [.atomic, .completeFileProtection]
            )
        } catch is CancellationError {
            guard scanID == id else { return }
            status = snapshot == nil ? "Scan stopped." : status
        } catch {
            guard scanID == id else { return }
            errorMessage = error.localizedDescription
            status = "Couldn’t sync \(document.networkKind.displayName) balance."
        }
    }
}
