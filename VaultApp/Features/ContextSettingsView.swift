import SwiftUI
import UIKit

struct ContextSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    @AppStorage("privacy.fetchLinkPreviews") private var fetchLinkPreviews = true
    @AppStorage(ContextSecurityPolicy.autoLockDefaultsKey) private var autoLockRaw = ContextSecurityPolicy.defaultAutoLock.rawValue
    @AppStorage(ContextSecurityPolicy.idleLockDefaultsKey) private var idleLockRaw = ContextSecurityPolicy.defaultIdleLock.rawValue
    @AppStorage(ContextSecurityPolicy.screenshotWarningDefaultsKey) private var warnOnScreenshot = true
    @AppStorage(ContextSecurityPolicy.concealInSwitcherDefaultsKey) private var concealInSwitcher = true
    @AppStorage(VaultTrashRetention.defaultsKey) private var trashRetentionRaw = VaultTrashRetention.default.rawValue
    @State private var currentPIN = ""
    @State private var newPIN = ""
    @State private var confirmation = ""
    @State private var showPINChange = false
    @State private var showRecoveryConfirmation = false
    @State private var showDuressSetup = false
    @State private var showRemoveDuressConfirmation = false
    @State private var showBackupExport = false
    @State private var showBackupImport = false
    @State private var backupDestination: URL?
    @State private var importingBackupURL: URL?
    @State private var isChoosingBackupFile = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button { showPINChange = true } label: {
                        Label("Change Storage PIN", systemImage: "number.square")
                    }
                    Button { showRecoveryConfirmation = true } label: {
                        Label(model.recoveryCode == nil ? "Create Recovery Code" : "View New Recovery Code", systemImage: "key.horizontal")
                    }
                    Button { showDuressSetup = true } label: {
                        Label(VaultDuressPIN.isConfigured ? "Change Duress PIN" : "Set Duress PIN", systemImage: "exclamationmark.shield")
                    }
                    if VaultDuressPIN.isConfigured {
                        Button(role: .destructive) { showRemoveDuressConfirmation = true } label: {
                            Label("Remove Duress PIN", systemImage: "xmark.shield")
                        }
                    }
                } header: {
                    Text("Security")
                } footer: {
                    Text("Your PIN wraps a random encryption key. A duress PIN makes this installation look new by forgetting its local storage connection; it never deletes or decrypts the vault.")
                }

                Section {
                    Picker(selection: $autoLockRaw) {
                        ForEach(ContextAutoLockInterval.allCases) { interval in
                            Text(interval.title).tag(interval.rawValue)
                        }
                    } label: {
                        Label("Lock After Leaving", systemImage: "lock.rotation")
                    }
                    Picker(selection: $idleLockRaw) {
                        ForEach(ContextAutoLockInterval.allCases.filter { $0 != .immediately }) { interval in
                            Text(interval.title).tag(interval.rawValue)
                        }
                    } label: {
                        Label("Lock When Idle", systemImage: "hourglass")
                    }
                    Toggle(isOn: $concealInSwitcher) {
                        Label("Conceal in App Switcher", systemImage: "rectangle.on.rectangle.slash")
                    }
                    Toggle(isOn: $warnOnScreenshot) {
                        Label("Warn on Screenshot", systemImage: "camera.viewfinder")
                    }
                } header: {
                    Text("Session Lock")
                } footer: {
                    Text("Returning after the chosen time asks for Face ID or your PIN and preserves what you had open. Idle locking never interrupts an active session. Hidden folders are always concealed in the app switcher regardless of these settings.")
                }

                if model.storageKind == .iCloudContainer {
                    Section {
                        Button {
                            model.syncToICloudNow()
                        } label: {
                            Label("Sync to iCloud Now", systemImage: "icloud.and.arrow.up")
                        }
                        Text("Imports and edits are committed to this iPhone first. Cloud sync runs separately so it cannot block the library from updating.")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } header: {
                        Text("Cloud Sync")
                    }
                }

                if let code = model.recoveryCode {
                    Section {
                        Text(code)
                            .font(.system(.body, design: .monospaced, weight: .semibold))
                            .textSelection(.enabled)
                            .accessibilityLabel("Recovery code \(code)")
                        Button {
                            UIPasteboard.general.string = code
                            model.statusMessage = "Recovery code copied."
                        } label: {
                            Label("Copy Recovery Code", systemImage: "doc.on.doc")
                        }
                    } header: {
                        Text("Recovery Code")
                    } footer: {
                        Text("Save this somewhere private. Context shows a newly generated recovery code only during this unlocked session.")
                    }
                }

                Section {
                    Toggle(isOn: $fetchLinkPreviews) {
                        Label("Fetch Link Previews", systemImage: "link.badge.plus")
                    }
                } header: {
                    Text("Privacy")
                } footer: {
                    Text(fetchLinkPreviews
                         ? "Opening visible link cards may contact their websites to retrieve titles and artwork."
                         : "Saved links remain private until you open them; Context will not fetch preview metadata automatically.")
                }

                Section {
                    LabeledContent("Indexed") {
                        Text("\(model.ocrIndexedEntryCount) of \(model.ocrEligibleEntryCount)")
                            .monospacedDigit()
                    }
                    if model.isOCRIndexing {
                        ProgressView(value: model.ocrIndexProgress ?? 0)
                        Button("Pause Indexing", role: .cancel) {
                            model.cancelOnDeviceOCRIndexing()
                        }
                    } else {
                        Button {
                            model.indexLibraryOnDevice()
                        } label: {
                            Label("Index Existing Library", systemImage: "text.viewfinder")
                        }
                        .disabled(model.ocrEligibleEntryCount == 0)
                    }
                    if let status = model.ocrIndexStatus {
                        Text(status)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("On-Device Text Search")
                } footer: {
                    Text("Images and PDFs are read with Apple Vision and PDFKit on this device. Text is stored only inside the encrypted manifest. Hidden folders require Face ID before indexing.")
                }

                Section {
                    LabeledContent("Transcribed") {
                        Text("\(model.transcribedEntryCount) of \(model.transcriptionEligibleEntryCount)")
                            .monospacedDigit()
                    }
                    if model.isTranscribing {
                        ProgressView(value: model.transcriptionProgress ?? 0)
                        Button("Pause Transcription", role: .cancel) {
                            model.cancelTranscription()
                        }
                    } else {
                        Button {
                            model.transcribeLibraryOnDevice()
                        } label: {
                            Label("Transcribe Audio & Video", systemImage: "waveform.badge.magnifyingglass")
                        }
                        .disabled(model.transcriptionEligibleEntryCount == 0)
                    }
                    if let status = model.transcriptionStatus {
                        Text(status)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("On-Device Transcripts")
                } footer: {
                    Text("Recordings are transcribed with Apple's on-device speech recognizer so they become searchable like your images and PDFs. Context refuses to transcribe at all if a device cannot do it locally, so audio is never sent to a server.")
                }

                Section {
                    Picker(selection: $trashRetentionRaw) {
                        ForEach(VaultTrashRetention.allCases) { retention in
                            Text(retention.title).tag(retention.rawValue)
                        }
                    } label: {
                        Label("Delete Trashed Items", systemImage: "trash.slash")
                    }
                    if model.unreachableLinkCount > 0 {
                        LabeledContent("Unreachable Links") {
                            Text(model.unreachableLinkCount.formatted())
                                .monospacedDigit()
                                .foregroundStyle(.orange)
                        }
                    }
                } header: {
                    Text("Maintenance")
                } footer: {
                    Text("Trashed items keep their encrypted files until they are permanently deleted, so a retention window is what actually reclaims space. Saved links are periodically re-checked, and only a definitive \"not found\" marks one unreachable.")
                }

                Section {
                    Button {
                        showBackupExport = true
                    } label: {
                        Label("Create Encrypted Backup", systemImage: "arrow.up.doc")
                    }
                    .disabled(model.isExportingBackup)
                    if model.isExportingBackup {
                        ProgressView(value: model.backupProgress ?? 0)
                    }
                    Button {
                        isChoosingBackupFile = true
                    } label: {
                        Label("Restore From Backup", systemImage: "arrow.down.doc")
                    }
                    .disabled(model.isBusy)
                } header: {
                    Text("Backup")
                } footer: {
                    Text("A backup is a single encrypted file protected by its own passphrase, so your library can survive a lost device even without iCloud. Restoring adds items alongside what you already have and never overwrites anything. The passphrase cannot be recovered.")
                }

                Section {
                    if model.isVerifyingIntegrity {
                        ProgressView(value: model.integrityProgress ?? 0)
                        Text("Decrypting and authenticating stored files…")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    } else {
                        if let report = model.integrityReport {
                            LabeledContent("Result") {
                                Label(
                                    report.isHealthy ? "All Readable" : "\(report.failedEntryIDs.count) Failed",
                                    systemImage: report.isHealthy ? "checkmark.seal.fill" : "xmark.seal.fill"
                                )
                                .foregroundStyle(report.isHealthy ? .green : .red)
                            }
                            LabeledContent("Verified", value: report.verifiedCount.formatted())
                            if report.wasSampled {
                                Text("Sampled the most recent items. Run a full check to verify everything.")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            if !report.failedNames.isEmpty {
                                ForEach(report.failedNames.prefix(5), id: \.self) { name in
                                    Label(name, systemImage: "exclamationmark.triangle.fill")
                                        .font(.caption)
                                        .foregroundStyle(.orange)
                                }
                            }
                        }
                        Button {
                            Task { await model.verifyIntegrity(full: false) }
                        } label: {
                            Label("Quick Verify", systemImage: "checkmark.shield")
                        }
                        Button {
                            Task { await model.verifyIntegrity(full: true) }
                        } label: {
                            Label("Verify Everything", systemImage: "shield.lefthalf.filled")
                        }
                    }
                } header: {
                    Text("Integrity")
                } footer: {
                    Text("Storage Health only confirms files are present. Integrity actually decrypts them and checks their authentication tags, which is what proves a file is still readable. A full check can take a while on a large library.")
                }

                if let breakdown = model.storageBreakdown {
                    Section {
                        LabeledContent("Active Content", value: ByteCountFormatter.string(fromByteCount: breakdown.activeByteCount, countStyle: .file))
                        LabeledContent("Trash", value: ByteCountFormatter.string(fromByteCount: breakdown.trashedByteCount, countStyle: .file))
                        LabeledContent("Pending Duplicates", value: ByteCountFormatter.string(fromByteCount: breakdown.duplicateByteCount, countStyle: .file))
                        LabeledContent("Thumbnails", value: ByteCountFormatter.string(fromByteCount: breakdown.thumbnailByteCount, countStyle: .file))
                        LabeledContent("Unreferenced", value: ByteCountFormatter.string(fromByteCount: breakdown.orphanedByteCount, countStyle: .file))
                        if breakdown.reclaimableByteCount > 0 {
                            Text("About \(ByteCountFormatter.string(fromByteCount: breakdown.reclaimableByteCount, countStyle: .file)) could be reclaimed.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                        if breakdown.orphanedByteCount > 0 {
                            Button(role: .destructive) {
                                Task { await model.reclaimOrphanedStorage() }
                            } label: {
                                Label("Remove Unreferenced Files", systemImage: "trash")
                            }
                        }
                    } header: {
                        Text("What's Using Space")
                    } footer: {
                        Text("Unreferenced files are encrypted objects no item points to anymore. Removing them cannot affect anything visible in your library.")
                    }
                }

                Section("Storage Health") {
                    if let report = model.healthReport {
                        LabeledContent("Status") {
                            Label(report.isHealthy ? "Healthy" : "Needs Attention", systemImage: report.isHealthy ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundStyle(report.isHealthy ? .green : .orange)
                        }
                        LabeledContent("Items", value: report.entryCount.formatted())
                        LabeledContent("Folders", value: report.folderCount.formatted())
                        LabeledContent("Encrypted Files", value: report.encryptedFileCount.formatted())
                        LabeledContent("Stored Size", value: ByteCountFormatter.string(fromByteCount: report.encryptedByteCount, countStyle: .file))
                        if !report.missingFileNames.isEmpty {
                            Label("\(report.missingFileNames.count) referenced file(s) are unavailable", systemImage: "exclamationmark.icloud")
                                .foregroundStyle(.orange)
                        }
                        if !report.orphanedFileNames.isEmpty {
                            Label("\(report.orphanedFileNames.count) unreferenced encrypted file(s) found", systemImage: "archivebox")
                                .foregroundStyle(.secondary)
                        }
                        Text("Checked \(report.checkedAt.formatted(date: .abbreviated, time: .shortened))")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ContentUnavailableView("Not Checked Yet", systemImage: "externaldrive.badge.questionmark", description: Text("Run a read-only check of encrypted file references."))
                    }
                    Button { Task { await model.checkStorageHealth() } } label: {
                        Label("Check Storage Health", systemImage: "checkmark.shield")
                    }
                }

                Section("About This Storage") {
                    LabeledContent("Format", value: "Authenticated VLT4")
                    LabeledContent("Encryption", value: "AES-GCM")
                    LabeledContent("Key Protection", value: "Wrapped 256-bit key")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $showPINChange) {
                PINChangeView(
                    currentPIN: $currentPIN,
                    newPIN: $newPIN,
                    confirmation: $confirmation,
                    isBusy: model.isBusy
                ) {
                    let changed = await model.changePIN(current: currentPIN, new: newPIN, confirmation: confirmation)
                    if changed {
                        currentPIN = ""
                        newPIN = ""
                        confirmation = ""
                        showPINChange = false
                    }
                }
            }
            .sheet(isPresented: $showDuressSetup) {
                DuressPINView(model: model, isPresented: $showDuressSetup)
            }
            .sheet(isPresented: $showBackupExport) {
                BackupPassphraseView(
                    title: "Create Backup",
                    explanation: "This passphrase protects the backup file itself. It is separate from your storage PIN and cannot be recovered if lost.",
                    requiresConfirmation: true,
                    actionLabel: "Create Backup"
                ) { passphrase in
                    let name = "Context-Backup-\(Date().formatted(.iso8601.year().month().day())).\(VaultBackupService.fileExtension)"
                    let destination = FileManager.default.temporaryDirectory.appendingPathComponent(name)
                    let created = await model.exportBackup(to: destination, passphrase: passphrase)
                    if created {
                        backupDestination = destination
                        showBackupExport = false
                    }
                    return created
                }
            }
            .sheet(isPresented: $showBackupImport) {
                BackupPassphraseView(
                    title: "Restore Backup",
                    explanation: "Enter the passphrase used when this backup was created. Restored items are added alongside your existing library.",
                    requiresConfirmation: false,
                    actionLabel: "Restore"
                ) { passphrase in
                    guard let url = importingBackupURL else { return false }
                    let restored = await model.importBackup(from: url, passphrase: passphrase)
                    if restored {
                        importingBackupURL = nil
                        showBackupImport = false
                    }
                    return restored
                }
            }
            .sheet(item: Binding(
                get: { backupDestination.map(BackupShareItem.init) },
                set: { if $0 == nil { backupDestination = nil } }
            )) { item in
                BackupShareSheet(url: item.url)
            }
            .fileImporter(
                isPresented: $isChoosingBackupFile,
                allowedContentTypes: [.data],
                allowsMultipleSelection: false
            ) { result in
                switch result {
                case .success(let urls):
                    guard let url = urls.first else { return }
                    importingBackupURL = url
                    showBackupImport = true
                case .failure(let error):
                    model.errorMessage = error.localizedDescription
                }
            }
            .confirmationDialog("Create a new recovery code?", isPresented: $showRecoveryConfirmation, titleVisibility: .visible) {
                Button("Create Recovery Code") { Task { _ = await model.generateRecoveryCode() } }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Creating a new code replaces any earlier recovery code for this storage.")
            }
            .confirmationDialog("Remove the duress PIN?", isPresented: $showRemoveDuressConfirmation, titleVisibility: .visible) {
                Button("Remove Duress PIN", role: .destructive) { model.removeDuressPIN() }
                Button("Cancel", role: .cancel) {}
            }
            .task { if model.healthReport == nil { await model.checkStorageHealth() } }
            .onDisappear { model.clearDisplayedRecoveryCode() }
        }
    }
}

private struct BackupShareItem: Identifiable {
    let url: URL
    var id: URL { url }
}

private struct BackupShareSheet: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: [url], applicationActivities: nil)
    }

    func updateUIViewController(_ controller: UIActivityViewController, context: Context) {}
}

/// Collects a backup passphrase. Deliberately a free-form passphrase rather
/// than a six-digit PIN: a backup file can be attacked offline, without the
/// rate limiting a device provides.
private struct BackupPassphraseView: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let explanation: String
    let requiresConfirmation: Bool
    let actionLabel: String
    let perform: (String) async -> Bool

    @State private var passphrase = ""
    @State private var confirmation = ""
    @State private var isWorking = false

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    SecureField("Backup passphrase", text: $passphrase)
                        .textContentType(.newPassword)
                        .textInputAutocapitalization(.never)
                    if requiresConfirmation {
                        SecureField("Confirm passphrase", text: $confirmation)
                            .textContentType(.newPassword)
                            .textInputAutocapitalization(.never)
                    }
                } footer: {
                    Text(explanation)
                }
                if isWorking {
                    Section { ProgressView() }
                }
            }
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isWorking)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(actionLabel) {
                        Task {
                            isWorking = true
                            _ = await perform(passphrase)
                            isWorking = false
                        }
                    }
                    .disabled(!isValid || isWorking)
                }
            }
        }
        .presentationDetents([.medium])
        .interactiveDismissDisabled(isWorking)
    }

    private var isValid: Bool {
        guard passphrase.count >= 8 else { return false }
        return requiresConfirmation ? passphrase == confirmation : true
    }
}

private struct DuressPINView: View {
    @ObservedObject var model: VaultViewModel
    @Binding var isPresented: Bool
    @State private var currentPIN = ""
    @State private var duressPIN = ""
    @State private var confirmation = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("Verify Storage PIN") { pinField("Current storage PIN", text: $currentPIN) }
                Section {
                    pinField("New six-digit duress PIN", text: $duressPIN)
                    pinField("Confirm duress PIN", text: $confirmation)
                } header: {
                    Text("Duress PIN")
                } footer: {
                    Text("Entering this at the storage unlock screen removes Context’s local pointer and biometric key. Your encrypted files remain untouched and can be reconnected later with the real PIN.")
                }
            }
            .navigationTitle("Duress PIN")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { isPresented = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            if await model.configureDuressPIN(currentPIN: currentPIN, duressPIN: duressPIN, confirmation: confirmation) {
                                isPresented = false
                            }
                        }
                    }
                    .disabled(!isValid || model.isBusy)
                }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private var isValid: Bool {
        [currentPIN, duressPIN, confirmation].allSatisfy { $0.count == 6 && $0.allSatisfy(\.isNumber) }
            && duressPIN == confirmation && duressPIN != currentPIN
    }

    private func pinField(_ title: String, text: Binding<String>) -> some View {
        SecureField(title, text: text)
            .keyboardType(.numberPad)
            .textContentType(.password)
            .onChange(of: text.wrappedValue) { _, value in
                text.wrappedValue = String(value.filter(\.isNumber).prefix(6))
            }
    }
}

private struct PINChangeView: View {
    @Environment(\.dismiss) private var dismiss
    @Binding var currentPIN: String
    @Binding var newPIN: String
    @Binding var confirmation: String
    let isBusy: Bool
    let save: () async -> Void

    var body: some View {
        NavigationStack {
            Form {
                Section("Current PIN") { securePINField("Current six-digit PIN", text: $currentPIN) }
                Section("New PIN") {
                    securePINField("New six-digit PIN", text: $newPIN)
                    securePINField("Confirm new PIN", text: $confirmation)
                }
            }
            .navigationTitle("Change PIN")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(!isValid || isBusy)
                }
            }
        }
        .presentationDetents([.medium])
    }

    private var isValid: Bool {
        [currentPIN, newPIN, confirmation].allSatisfy { $0.count == 6 && $0.allSatisfy(\.isNumber) }
            && newPIN == confirmation
    }

    private func securePINField(_ title: String, text: Binding<String>) -> some View {
        SecureField(title, text: text)
            .keyboardType(.numberPad)
            .textContentType(.password)
            .onChange(of: text.wrappedValue) { _, value in
                let digits = value.filter(\.isNumber)
                text.wrappedValue = String(digits.prefix(6))
            }
    }
}

struct DuplicateReviewView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel

    var body: some View {
        NavigationStack {
            Group {
                if model.duplicateReviewEntries.isEmpty {
                    ContentUnavailableView("No Duplicates to Review", systemImage: "checkmark.circle", description: Text("Potential duplicate imports will appear here before they use cloud storage."))
                } else {
                    List {
                        Section {
                            ForEach(model.duplicateReviewEntries) { entry in
                                VStack(alignment: .leading, spacing: 10) {
                                    Label(entry.originalName, systemImage: entry.kind.systemImage)
                                        .font(.headline)
                                    HStack {
                                        Text(entry.displaySize)
                                        if let similarity = entry.duplicateSimilarity {
                                            Text("\(similarity, format: .percent.precision(.fractionLength(0))) match")
                                        }
                                    }
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    HStack {
                                        Button("Keep") { model.moveEntries(ids: [entry.id], to: nil) }
                                            .buttonStyle(.borderedProminent)
                                        Button("Discard", role: .destructive) { model.moveToTrash(ids: [entry.id]) }
                                            .buttonStyle(.bordered)
                                    }
                                }
                                .padding(.vertical, 6)
                            }
                        } header: {
                            Text("Review before these local encrypted copies are added to cloud storage.")
                        }
                    }
                }
            }
            .navigationTitle("Duplicate Review")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
                if !model.duplicateReviewEntries.isEmpty {
                    ToolbarItemGroup(placement: .confirmationAction) {
                        Menu("Review All") {
                            Button("Keep All") { model.moveEntries(ids: Set(model.duplicateReviewEntries.map(\.id)), to: nil) }
                            Button("Discard All", role: .destructive) { model.moveToTrash(ids: Set(model.duplicateReviewEntries.map(\.id))) }
                        }
                    }
                }
            }
        }
    }
}
