import SwiftUI

struct BitcoinWalletImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    enum ImportMode: String, CaseIterable, Identifiable {
        case watchOnly = "Address"
        case seedPhrase = "Seed Phrase"
        var id: String { rawValue }
    }
    @State private var importMode: ImportMode = .watchOnly
    @State private var selectedNetwork: BitcoinWalletService.CryptoNetwork = .ethereum
    @State private var address = ""
    @State private var label = ""
    @State private var mnemonic = ""
    @State private var passphrase = ""
    @State private var revealPassphrase = false
    @State private var isSaving = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Picker("Import Type", selection: $importMode) {
                        ForEach(ImportMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                }

                if importMode == .watchOnly {
                    Section {
                        Picker("Network", selection: $selectedNetwork) {
                            ForEach(BitcoinWalletService.CryptoNetwork.allCases) { net in
                                Label(net.displayName, systemImage: net.systemImage).tag(net)
                            }
                        }
                        TextField(selectedNetwork.addressPlaceholder, text: $address)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.body.monospaced())
                        TextField("Account name (optional)", text: $label)
                            .textInputAutocapitalization(.words)
                    } header: {
                        Text("Public Address")
                    } footer: {
                        Text("Watch-only accounts track balances and activity safely using only the public address. No seed phrase or private key is stored.")
                    }
                } else {
                Section {
                    TextField("Wallet name", text: $label)
                        .textInputAutocapitalization(.words)
                    TextField("12, 15, 18, 21, or 24 words", text: $mnemonic, axis: .vertical)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .font(.body.monospaced())
                        .lineLimit(4...8)
                    if revealPassphrase {
                        TextField("Optional passphrase", text: $passphrase)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } else {
                        SecureField("Optional passphrase", text: $passphrase)
                            .textInputAutocapitalization(.never)
                    }
                    Toggle("Show passphrase", isOn: $revealPassphrase)
                } header: {
                    Text("Seed Phrase")
                } footer: {
                    Text("The phrase is encrypted into this vault on the iPhone. The seed is never sent to an API.")
                }
                }
            }
            .navigationTitle(importMode == .watchOnly ? "Add Watch-Only Wallet" : "Import Bitcoin Wallet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(importMode == .watchOnly ? "Add" : "Import") { Task { await save() } }
                        .disabled(isSaving || isSaveDisabled)
                }
            }
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled(isSaving)
    }

    private var isSaveDisabled: Bool {
        if importMode == .watchOnly {
            return !BitcoinWalletService.isValidAddress(address, for: selectedNetwork)
        }
        return BitcoinWalletService.normalizeMnemonic(mnemonic).isEmpty
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        do {
            let document: BitcoinWalletService.Document
            if importMode == .watchOnly {
                document = try BitcoinWalletService.makeWatchOnlyDocument(
                    address: address,
                    network: selectedNetwork,
                    label: label
                )
            } else {
                document = try BitcoinWalletService.makeDocument(
                    mnemonic: mnemonic,
                    passphrase: passphrase,
                    label: label
                )
            }
            let payload = try BitcoinWalletService.makeImportPayload(from: document)
            let imported = await model.importPayloads([payload])
            if imported { dismiss() }
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }
}

struct BitcoinWalletRequest: Identifiable {
    let id = UUID()
    let entry: VaultEntry
    let document: BitcoinWalletService.Document
}

struct BitcoinWalletBalanceSummary: View {
    let walletID: UUID
    @State private var snapshot: BitcoinWalletSnapshot?
    @State private var usdPrice: Double?

    var body: some View {
        Group {
            if let snapshot {
                let coinAmount = snapshot.balance ?? snapshot.totalBTC
                if let usdPrice {
                    Text("\((coinAmount * usdPrice).formatted(.currency(code: "USD"))) · \(snapshot.displayAmount)")
                } else {
                    Text(snapshot.displayAmount)
                }
            } else {
                Text("Balance pending sync")
            }
        }
        .task(id: walletID) {
            snapshot = BitcoinWalletService.loadSnapshot(for: walletID)
            let currency = snapshot?.currency ?? "BTC"
            usdPrice = try? await BitcoinWalletService.fetchUSDPrice(for: currency)
        }
    }
}

struct BitcoinWalletView: View {
    let request: BitcoinWalletRequest
    @Environment(\.dismiss) private var dismiss
    @StateObject private var scanner = BitcoinWalletScanner()
    @State private var revealSeed = false

    var body: some View {
        NavigationStack {
            List {
                Section {
                    if let snapshot = scanner.snapshot {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(headlineAmount(snapshot))
                                .font(.largeTitle.weight(.semibold).monospacedDigit())
                            if let price = scanner.usdPrice {
                                let val = (snapshot.balance ?? snapshot.totalBTC) * price
                                Text(val.formatted(.currency(code: "USD")))
                                    .font(.title3.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            } else {
                                Text(scanner.priceStatus)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                            }
                            if let sats = snapshot.totalSats {
                                Text(Self.satFormatter.string(from: NSNumber(value: sats)) ?? "\(sats) sats")
                                    .font(.subheadline.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 4)
                        if let confirmed = snapshot.confirmedSats {
                            LabeledContent("Confirmed", value: Self.formatSats(confirmed))
                        }
                        if let pending = snapshot.pendingSats {
                            LabeledContent("Pending", value: Self.formatSats(pending))
                        }
                        LabeledContent(request.document.isWatchOnly ? "Address" : "Receive", value: snapshot.receiveAddress)
                            .textSelection(.enabled)
                    } else {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("Balance pending sync")
                                .foregroundStyle(.secondary)
                            if let progress = scanner.progress {
                                ProgressView(value: progress)
                            } else if scanner.isScanning {
                                ProgressView()
                            }
                        }
                        .padding(.vertical, 8)
                    }
                } header: {
                    Text(request.document.label)
                } footer: {
                    Text(scanner.status)
                    if let snapshot = scanner.snapshot {
                        Text("Balance updated \(snapshot.lastUpdated.formatted(date: .abbreviated, time: .shortened))")
                    }
                }

                if !request.document.isWatchOnly {
                    Section("Transactions") {
                        if let transactions = scanner.snapshot?.transactions, !transactions.isEmpty {
                            ForEach(transactions) { transaction in
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack {
                                        Text(transaction.netSats >= 0 ? "Received" : "Sent")
                                            .font(.subheadline.weight(.semibold))
                                        Spacer()
                                        Text(Self.signedSats(transaction.netSats))
                                            .font(.subheadline.monospacedDigit())
                                            .foregroundStyle(transaction.netSats >= 0 ? Color.green : Color.primary)
                                    }
                                    Text(transaction.txid)
                                        .font(.caption.monospaced())
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    Text(transaction.confirmed ? confirmationLabel(transaction) : "Unconfirmed")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                .padding(.vertical, 2)
                            }
                        } else {
                            Text(scanner.isScanning ? "Syncing wallet history…" : "No transactions matched yet.")
                                .foregroundStyle(.secondary)
                        }
                    }

                    Section {
                        DisclosureGroup("Show seed phrase", isExpanded: $revealSeed) {
                            Text(request.document.normalizedMnemonic)
                                .font(.body.monospaced())
                                .textSelection(.enabled)
                        }
                    } footer: {
                        Text("This phrase stays encrypted in the vault. Public wallet addresses are checked against the Bitcoin network; the seed phrase never leaves this iPhone.")
                    }
                } else {
                    Section {
                        Label("Watch-Only Account", systemImage: "eye")
                        Text("This account is monitored using its public address. No seed phrase or private key is stored on this device.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } header: {
                        Text("Account Type")
                    }
                }
            }
            .navigationTitle("\(request.document.networkKind.displayName) Wallet")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Done") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if scanner.isScanning {
                        Button("Stop") { scanner.stop() }
                    } else {
                        Button(request.document.isWatchOnly ? "Refresh" : "Scan") {
                            scanner.start(document: request.document, walletID: request.entry.id)
                        }
                    }
                }
            }
            .alert("Bitcoin Wallet", isPresented: Binding(
                get: { scanner.errorMessage != nil },
                set: { if !$0 { scanner.errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) { scanner.errorMessage = nil }
            } message: {
                Text(scanner.errorMessage ?? "")
            }
        }
        .onAppear {
            scanner.start(document: request.document, walletID: request.entry.id)
        }
        .onDisappear {
            scanner.stop()
        }
    }

    private func confirmationLabel(_ transaction: BitcoinWalletTransaction) -> String {
        if let date = transaction.confirmedAt {
            return date.formatted(date: .abbreviated, time: .shortened)
        }
        if let height = transaction.height {
            return "Block \(height)"
        }
        return "Confirmed"
    }

    private func headlineAmount(_ snapshot: BitcoinWalletSnapshot) -> String {
        if snapshot.currency == "BTC" || (snapshot.currency == nil && snapshot.totalSats != nil) {
            return Self.btcFormatter.string(from: NSNumber(value: snapshot.totalBTC)) ?? "0 BTC"
        }
        return snapshot.displayAmount
    }

    private static let btcFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.minimumFractionDigits = 2
        formatter.maximumFractionDigits = 8
        formatter.positiveSuffix = " BTC"
        formatter.negativeSuffix = " BTC"
        return formatter
    }()

    private static let satFormatter: NumberFormatter = {
        let formatter = NumberFormatter()
        formatter.numberStyle = .decimal
        formatter.positiveSuffix = " sats"
        formatter.negativeSuffix = " sats"
        return formatter
    }()

    private static func formatSats(_ value: UInt64) -> String {
        satFormatter.string(from: NSNumber(value: value)) ?? "\(value) sats"
    }

    private static func signedSats(_ value: Int64) -> String {
        let formatted = satFormatter.string(from: NSNumber(value: abs(value))) ?? "\(abs(value)) sats"
        return value >= 0 ? "+\(formatted)" : "-\(formatted)"
    }
}
