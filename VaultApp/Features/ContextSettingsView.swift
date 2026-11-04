import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ContextSettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    var onLinkeeperImportStarted: () -> Void = {}
    @AppStorage("privacy.fetchLinkPreviews") private var fetchLinkPreviews = true
    @AppStorage("privacy.fetchHiddenLinkPreviews") private var fetchHiddenLinkPreviews = true
    @AppStorage(VaultViewModel.convertWebLinksDefaultsKey) private var convertWebLinks = true
    @AppStorage(SocialResolver.baseURLDefaultsKey) private var instagramResolverURL = SocialResolver.defaultBaseURL
    @AppStorage(ContextSecurityPolicy.autoLockDefaultsKey) private var autoLockRaw = ContextSecurityPolicy.defaultAutoLock.rawValue
    @AppStorage(ContextSecurityPolicy.idleLockDefaultsKey) private var idleLockRaw = ContextSecurityPolicy.defaultIdleLock.rawValue
    @AppStorage(ContextSecurityPolicy.screenshotWarningDefaultsKey) private var warnOnScreenshot = true
    @AppStorage(ContextSecurityPolicy.concealInSwitcherDefaultsKey) private var concealInSwitcher = true
    @AppStorage(ContextSecurityPolicy.faceIDOnLaunchDefaultsKey) private var requireFaceIDOnLaunch = false
    @AppStorage(VaultTrashRetention.defaultsKey) private var trashRetentionRaw = VaultTrashRetention.default.rawValue
    @AppStorage(VaultCloudOffload.enabledDefaultsKey) private var cloudOffloadEnabled = true
    @AppStorage(VaultCloudOffloadRetention.defaultsKey) private var cloudOffloadRetentionRaw = VaultCloudOffloadRetention.default.rawValue
    @AppStorage(VaultOffloadBudget.defaultsKey) private var offloadBudgetRaw = VaultOffloadBudget.default.rawValue
    @AppStorage(VaultStorageOptimization.enabledDefaultsKey) private var storageOptimizationEnabled = true
    @AppStorage(VaultStorageOptimization.mediaQualityDefaultsKey) private var storageOptimizationQualityRaw = MediaCompressionChoice.fullHD.rawValue
    @AppStorage(ContextHighlightColor.defaultsKey) private var highlightColor: ContextHighlightColor = .blue
    @State private var libraryCounts = SettingsLibraryCounts()
    @State private var duressConfigured = false
    @State private var showRecoveryConfirmation = false
    @State private var showRecoveryCodeCheck = false
    @State private var showDuressSetup = false
    @State private var showRemoveDuressConfirmation = false
    @State private var showBackupExport = false
    @State private var showBackupImport = false
    @State private var showLinkeeperImport = false
    @State private var backupDestination: URL?
    @State private var importingBackupURL: URL?
    @State private var isChoosingBackupFile = false
    @State private var instagramAccessKeyDraft = ""
    @State private var instagramAccessKeyStatus: String?

   var body: some View {
       NavigationStack {
           Form {
               Section {
                    HStack {
                        Text("Highlight Color")
                        Spacer()
                        Text(highlightColor.title)
                            .foregroundStyle(.secondary)
                    }

                    HStack(spacing: 14) {
                        ForEach(ContextHighlightColor.allCases) { option in
                            Button {
                                withAnimation(.spring(response: 0.25, dampingFraction: 0.75)) {
                                    highlightColor = option
                                }
                            } label: {
                                ZStack {
                                    Circle()
                                        .fill(option.color)
                                        .frame(width: 36, height: 36)
                                    if highlightColor == option {
                                        Image(systemName: "checkmark")
                                            .font(.system(size: 14, weight: .bold))
                                            .foregroundStyle(.white)
                                    }
                                }
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel(option.title)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.vertical, 4)
                    .accessibilityIdentifier("settings.highlightColor")
                } header: {
                    Text("Appearance")
                } footer: {
                    Text("Changes highlights, buttons, and selections throughout Context.")
                }

                Section {
                    if model.hasRetirablePIN {
                        Button { showRecoveryCodeCheck = true } label: {
                            Label("Remove Old PIN", systemImage: "lock.slash")
                        }
                    }
                    Button { showRecoveryConfirmation = true } label: {
                        Label("Create New Recovery Code", systemImage: "key.horizontal")
                    }
                    Button { showDuressSetup = true } label: {
                        Label(duressConfigured ? "Change Duress PIN" : "Set Duress PIN", systemImage: "exclamationmark.shield")
                    }
                    if duressConfigured {
                        Button(role: .destructive) { showRemoveDuressConfirmation = true } label: {
                            Label("Remove Duress PIN", systemImage: "xmark.shield")
                        }
                    }
                } header: {
                    Text("Security")
                } footer: {
                    Text("Face ID releases a random 256-bit key kept in this iPhone’s Keychain; the recovery code is the only other copy. A duress PIN, typed into the lock screen’s recovery code field, makes this installation look new by forgetting its local storage connection; it never deletes or decrypts the vault.")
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
                    Toggle(isOn: Binding(
                        get: { requireFaceIDOnLaunch },
                        set: { model.setRequiresFaceIDOnLaunch($0) }
                    )) {
                        Label("Require Face ID to Open", systemImage: "faceid")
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
                    Text("Off by default — Context opens straight into your library, even after iOS closes it in the background. If you choose a lock time, returning after it asks for Face ID or your PIN and preserves what you had open. Idle locking never interrupts an active session. Hidden folders stay guarded by Face ID and relock on their own regardless of these settings.")
                }

                if model.hasVault, model.storageKind != nil {
                    if model.isCloudBackedStorage {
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

                        Section {
                            Toggle(isOn: $cloudOffloadEnabled) {
                                Label("Free Up Local Storage", systemImage: "icloud.and.arrow.up.fill")
                            }
                            if cloudOffloadEnabled {
                                Picker(selection: $cloudOffloadRetentionRaw) {
                                    ForEach(VaultCloudOffloadRetention.allCases) { retention in
                                        Text(retention.title).tag(retention.rawValue)
                                    }
                                } label: {
                                    Label("Keep Local Copies", systemImage: "clock.arrow.circlepath")
                                }
                                Picker(selection: $offloadBudgetRaw) {
                                    ForEach(VaultOffloadBudget.allCases) { budget in
                                        Text(budget.title).tag(budget.rawValue)
                                    }
                                } label: {
                                    Label("Local Storage Limit", systemImage: "internaldrive")
                                }
                                if let summary = model.cloudOffloadSummary {
                                    LabeledContent("On This iPhone") {
                                        Text(ByteCountFormatter.string(fromByteCount: summary.localByteCount, countStyle: .file))
                                            .monospacedDigit()
                                    }
                                    if summary.cloudOnlyEntryCount > 0 {
                                        LabeledContent("In iCloud Only") {
                                            Text(ByteCountFormatter.string(fromByteCount: summary.cloudOnlyByteCount, countStyle: .file))
                                                .monospacedDigit()
                                                .foregroundStyle(.secondary)
                                        }
                                    }
                                }
                                Button {
                                    Task { await model.reclaimCloudBackedStorage(force: true) }
                                } label: {
                                    Label("Free Up Space Now", systemImage: "arrow.down.circle")
                                }
                                .disabled(model.isReclaimingCloudStorage || !model.isUnlocked)
                                if model.isReclaimingCloudStorage {
                                    HStack(spacing: 10) {
                                        ProgressView()
                                        Text("Clearing local copies…")
                                            .foregroundStyle(.secondary)
                                    }
                                }
                            }
                        } header: {
                            Text("Local Copies")
                        } footer: {
                            Text("Once an item is uploaded, its local copy is dropped when you have not opened it for this long, and it downloads again the moment you open it. The app also keeps its total local footprint under the storage limit by dropping least recently used items. Nothing is removed until iCloud is verified to hold the same file, so no item is ever lost. Favorites, items still compressing, and anything you downloaded with the long-press Download action stay on this iPhone.")
                        }
                        .onChange(of: cloudOffloadRetentionRaw) { _, _ in
                            Task { await model.reclaimCloudBackedStorage() }
                        }
                        .onChange(of: offloadBudgetRaw) { _, _ in
                            Task { await model.reclaimCloudBackedStorage() }
                        }
                        .onChange(of: cloudOffloadEnabled) { _, enabled in
                            guard enabled else { return }
                            Task { await model.reclaimCloudBackedStorage() }
                        }
                    } else {
                        Section {
                            Label("Storage Is On This iPhone", systemImage: "iphone")
                                .foregroundStyle(.secondary)
                            Text("Streaming from iCloud and automatic local-copy cleanup only run while your vault uses the iCloud location.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                            if model.storageKind == .appContainer {
                                Button {
                                    model.useICloudStorage()
                                } label: {
                                    Label("Move to iCloud", systemImage: "icloud.and.arrow.up")
                                }
                            }
                        } header: {
                            Text("Local Copies")
                        } footer: {
                            Text("Nothing moves until iCloud holds an encrypted, verified copy. Local files are never deleted without that mirror.")
                        }
                    }

                    Section {
                        Toggle(isOn: $storageOptimizationEnabled) {
                            Label("Space-Saving Storage", systemImage: "archivebox.fill")
                        }
                        if storageOptimizationEnabled {
                            Picker(selection: $storageOptimizationQualityRaw) {
                                Text("High (1080p)").tag(MediaCompressionChoice.fullHD.rawValue)
                                Text("Compact (720p)").tag(MediaCompressionChoice.HD.rawValue)
                            } label: {
                                Label("Photo & Video Quality", systemImage: "photo.on.rectangle")
                            }
                            let remaining = model.storageOptimizationCandidateCount
                            LabeledContent("Not Yet Optimized") {
                                Text("\(remaining)")
                                    .monospacedDigit()
                                    .foregroundStyle(.secondary)
                            }
                            Button {
                                model.optimizeExistingStorage()
                            } label: {
                                Label("Optimize Existing Library", systemImage: "wand.and.stars")
                            }
                            .disabled(!model.isUnlocked || remaining == 0)
                        }
                    } header: {
                        Text("Storage Optimization")
                    } footer: {
                        Text("New photos and saved posts are stored as HEIC and videos as HEVC at the selected quality, keeping capture date, location and HDR. Documents use stronger compression before encryption. The existing library is re-encoded in the background, smallest items first, and resumes whenever iOS allows. Items that are already efficient are left untouched. Re-encoding photos and videos is lossy and permanent.")
                    }
                }

                Section {
                    Toggle(isOn: $fetchLinkPreviews) {
                        Label("Fetch Link Previews", systemImage: "link.badge.plus")
                    }
                    Toggle(isOn: $fetchHiddenLinkPreviews) {
                        Label("Previews for Hidden Links", systemImage: "eye.slash")
                    }
                    .disabled(!fetchLinkPreviews)
                    Toggle(isOn: $convertWebLinks) {
                        Label("Save Media From Links", systemImage: "photo.on.rectangle.angled")
                    }
                } header: {
                    Text("Privacy")
               } footer: {
                   Text((fetchLinkPreviews
                        ? "Opening visible link cards may contact their websites to retrieve titles and artwork."
                            + (fetchHiddenLinkPreviews ? " Links in Hidden folders are included while that folder is open." : " Links in Hidden folders never contact their websites.")
                        : "Saved links remain private until you open them; Context will not fetch preview metadata automatically.")
                        + (convertWebLinks
                            ? " Imported links to a photo or video save that media; pages with several photos or videos are archived locally with everything playable."
                            : ""))
               }

                Section {
                    NavigationLink {
                        AppIconPickerView()
                    } label: {
                        Label("App Icon", systemImage: "app.badge")
                    }
                }

                Section {
                    NavigationLink {
                        XMediaBrowser(model: model, initialRoute: .login)
                    } label: {
                        Label("X / Twitter Login & Media", systemImage: "photo.on.rectangle")
                    }
                } header: {
                    Text("X / Twitter")
                } footer: {
                    Text("Sign in on X’s own page to browse profiles, search, bookmarks, and your timeline as a gallery. Your login stays in this device’s web session and can archive posts your account can access.")
                }

                Section {
                    NavigationLink {
                        InstagramLoginView()
                    } label: {
                        Label("Sign In to Instagram", systemImage: "person.crop.circle")
                    }
                } header: {
                    Text("Instagram")
                } footer: {
                    Text("Sign in to save posts your Instagram account can access. Your session stays on this device.")
                }

                Section {
                    NavigationLink {
                        TumblrAPIConnectView()
                    } label: {
                        Label("Connect Tumblr with Safari", systemImage: "safari")
                    }
                    NavigationLink {
                        TumblrLoginView()
                    } label: {
                        Label("Sign In to Tumblr", systemImage: "person.crop.circle")
                    }
                } header: {
                    Text("Tumblr")
                } footer: {
                    Text("Connect through Safari to use Google sign-in, or sign in with a Tumblr password. Your credentials stay on this device.")
                }

                Section {
                    Button {
                        showLinkeeperImport = true
                    } label: {
                        Label("Import Linkeeper Bookmarks", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        Task { await model.archiveSocialLinks() }
                    } label: {
                        Label("Archive Social Posts", systemImage: "archivebox")
                    }
                    .disabled(model.isSocialLinkArchiveRunning)
                } header: {
                    Text("Links")
                } footer: {
                    Text("Archives saved social links on demand. Newly shared Tumblr posts are also archived automatically after they are saved.")
                }

                Section {
                    TextField("https://your-resolver.example.ts.net", text: $instagramResolverURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .accessibilityIdentifier("settings.instagramResolverURL")
                    HStack {
                        SecureField("Access key", text: $instagramAccessKeyDraft)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("settings.instagramResolverKey")
                        Button("Save") { saveInstagramAccessKey() }
                            .disabled(instagramAccessKeyDraft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    }
                    if SocialResolver.accessKey != nil {
                        Button(role: .destructive) {
                            SocialResolver.removeAccessKey()
                            instagramAccessKeyDraft = ""
                            instagramAccessKeyStatus = "Access key removed."
                        } label: {
                            Label("Forget Access Key", systemImage: "key.slash")
                        }
                    }
                    if let instagramAccessKeyStatus {
                        Text(instagramAccessKeyStatus)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                } header: {
                    Text("Social Resolver")
                } footer: {
                    Text("Instagram serves some posts only to signed-in clients. An optional resolver can archive them using its own session; Context keeps only its access key in this iPhone’s Keychain.")
                }

                Section {
                    LabeledContent("Indexed") {
                        Text("\(libraryCounts.ocrIndexedEntryCount) of \(libraryCounts.ocrEligibleEntryCount)")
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
                        .disabled(libraryCounts.ocrEligibleEntryCount == 0)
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
                        Text("\(libraryCounts.transcribedEntryCount) of \(libraryCounts.transcriptionEligibleEntryCount)")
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
                        .disabled(libraryCounts.transcriptionEligibleEntryCount == 0)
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
                    if libraryCounts.unreachableLinkCount > 0 {
                        LabeledContent("Unreachable Links") {
                            Text(libraryCounts.unreachableLinkCount.formatted())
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
                            if report.skippedCloudOnlyCount > 0 {
                                LabeledContent("In iCloud Only", value: report.skippedCloudOnlyCount.formatted())
                            }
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
                        if breakdown.cloudOnlyByteCount > 0 {
                            LabeledContent("In iCloud Only", value: ByteCountFormatter.string(fromByteCount: breakdown.cloudOnlyByteCount, countStyle: .file))
                        }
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
                        if let stranded = model.strandedCloudStorage {
                            LabeledContent(
                                "Stranded in iCloud",
                                value: ByteCountFormatter.string(fromByteCount: stranded.byteCount, countStyle: .file)
                            )
                            Button(role: .destructive) {
                                Task { await model.reclaimStrandedCloudStorage() }
                            } label: {
                                Label("Remove From iCloud", systemImage: "icloud.slash")
                            }
                        }
                    } header: {
                        Text("What's Using Space")
                    } footer: {
                        Text("Unreferenced files are encrypted objects no item points to anymore. Removing them cannot affect anything visible in your library. Files stranded in iCloud are mirror copies of items already deleted here; removing them does not touch anything on this device, including Trash.")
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
                        if report.cloudOnlyFileCount > 0 {
                            LabeledContent("In iCloud Only", value: report.cloudOnlyFileCount.formatted())
                        }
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

                Section("Attribution") {
                    Text("Instagram embed-context extraction adapts cobalt's instagram service (AGPL-3.0, imputnet/cobalt). Source: https://github.com/imputnet/cobalt")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("The optional Instagram resolver uses aiograpi-rest (MIT, subzeroid/aiograpi-rest) with aiograpi, a maintained Instagram private-API client. Source: https://github.com/subzeroid/aiograpi-rest")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Text("Social post fallback reads from third-party mirrors and metadata readers (vxtwitter, X syndication, Microlink) when the platform itself stops serving public post data.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("About This Storage") {
                    LabeledContent("Format", value: "Authenticated VLT6")
                    LabeledContent("Encryption", value: "AES-256-GCM")
                    LabeledContent("Key Protection", value: "Face ID + recovery code")
                }
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .sheet(isPresented: $showRecoveryCodeCheck) {
                RecoveryCodeCheckView(model: model) { showRecoveryCodeCheck = false }
            }
            .sheet(isPresented: $showDuressSetup, onDismiss: {
                Task { await refreshDuressStatus() }
            }) {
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
            .sheet(isPresented: $showLinkeeperImport) {
                LinkeeperImportView(model: model, onImportStarted: onLinkeeperImportStarted)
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
                Button("Create Recovery Code") {
                    Task { if await model.generateRecoveryCode() != nil { showRecoveryCodeCheck = true } }
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Your current recovery code stops working immediately. You’ll type the new one back to confirm you saved it.")
            }
            .confirmationDialog("Remove the duress PIN?", isPresented: $showRemoveDuressConfirmation, titleVisibility: .visible) {
                Button("Remove Duress PIN", role: .destructive) {
                    model.removeDuressPIN()
                    duressConfigured = false
                }
                Button("Cancel", role: .cancel) {}
            }
            .task(id: model.libraryRevision) {
                let entries = model.manifest.entries
                let counts = await Task.detached(priority: .utility) {
                    SettingsLibraryCounts(entries: entries)
                }.value
                guard !Task.isCancelled else { return }
                libraryCounts = counts
            }
            .task { await refreshDuressStatus() }
            .task { if model.healthReport == nil { await model.checkStorageHealth() } }
            .onDisappear { model.clearDisplayedRecoveryCode() }
        }
    }

    private func refreshDuressStatus() async {
        let configured = await Task.detached(priority: .utility) {
            VaultDuressPIN.isConfigured
        }.value
        guard !Task.isCancelled else { return }
        duressConfigured = configured
    }

    private func saveInstagramAccessKey() {
        do {
            try SocialResolver.saveAccessKey(instagramAccessKeyDraft)
            instagramAccessKeyDraft = ""
            instagramAccessKeyStatus = "Access key saved."
        } catch {
            instagramAccessKeyStatus = "Could not save the access key."
        }
    }

}

private struct SettingsLibraryCounts: Sendable {
    var ocrIndexedEntryCount = 0
    var ocrEligibleEntryCount = 0
    var transcribedEntryCount = 0
    var transcriptionEligibleEntryCount = 0
    var unreachableLinkCount = 0

    init(entries: [VaultEntry] = []) {
        var supportedTypes: [String: (ocr: Bool, transcription: Bool)] = [:]
        for entry in entries {
            if entry.ocrVersion == VaultOCRService.currentVersion { ocrIndexedEntryCount += 1 }
            if entry.transcriptVersion == VaultTranscriptionService.currentVersion { transcribedEntryCount += 1 }
            guard entry.deletedAt == nil else { continue }
            if entry.unreachableLink { unreachableLinkCount += 1 }
            guard !entry.ephemeralDuplicate else { continue }
            let support: (ocr: Bool, transcription: Bool)
            if let cached = supportedTypes[entry.contentTypeIdentifier] {
                support = cached
            } else {
                let type = entry.contentType
                support = (VaultOCRService.supports(type), VaultTranscriptionService.supports(type))
                supportedTypes[entry.contentTypeIdentifier] = support
            }
            if support.ocr { ocrEligibleEntryCount += 1 }
            if support.transcription { transcriptionEligibleEntryCount += 1 }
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
        guard passphrase.count >= 12 else { return false }
        return requiresConfirmation ? passphrase == confirmation : true
    }
}

private struct DuressPINView: View {
    @ObservedObject var model: VaultViewModel
    @Binding var isPresented: Bool
    @State private var duressPIN = ""
    @State private var confirmation = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    pinField("Six-digit duress PIN", text: $duressPIN)
                    pinField("Confirm duress PIN", text: $confirmation)
                } header: {
                    Text("Duress PIN")
                } footer: {
                    Text("Typing this into the recovery code field on the lock screen removes Context’s local pointer and biometric key. Your encrypted files remain untouched and can be reconnected later with your recovery code. Saving asks for Face ID.")
                }
            }
            .navigationTitle("Duress PIN")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { isPresented = false } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        Task {
                            if await model.configureDuressPIN(duressPIN: duressPIN, confirmation: confirmation) {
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
        [duressPIN, confirmation].allSatisfy { $0.count == 6 && $0.allSatisfy(\.isNumber) }
            && duressPIN == confirmation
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

struct DuplicateReviewView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel

    private var entries: [VaultEntry] {
        model.duplicateReviewEntries.sorted { $0.lastAccessDate > $1.lastAccessDate }
    }

    var body: some View {
        NavigationStack {
            Group {
                if entries.isEmpty {
                    ContentUnavailableView("No Duplicates to Review", systemImage: "checkmark.circle", description: Text("Potential duplicate imports will appear here before they use cloud storage."))
                } else {
                    List {
                        Section {
                            ForEach(entries) { entry in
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
                                        Button("Discard", role: .destructive) { model.moveToTrash(entryIDs: [entry.id]) }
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
                            Button("Discard All", role: .destructive) { model.moveToTrash(entryIDs: Set(model.duplicateReviewEntries.map(\.id))) }
                        }
                    }
                }
            }
        }
    }
}

struct LinkeeperImportView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    var onImportStarted: () -> Void = {}
    @State private var choosingFile = false
    @State private var archivePages = true
    @State private var parsed: LinkeeperImport.Result?
    @State private var filename = ""
    @State private var status = ""
    @State private var assignments: [String: LinkeeperFolderAssignment] = [:]
    @State private var folderNames: [String: String] = [:]

    private var availableFolders: [VaultFolder] {
        model.currentFolders
            .filter { !$0.privateFolder && !$0.hiddenFolder }
            .sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Button(filename.isEmpty ? "Choose Markdown Export…" : filename) { choosingFile = true }
                    if let parsed {
                        LabeledContent("Links", value: "\(parsed.bookmarks.count)")
                        if parsed.skipped > 0 {
                            Text("\(parsed.skipped) duplicate or unsupported lines skipped.")
                                .foregroundStyle(.secondary)
                        }
                    }
                } footer: {
                    Text("Choose a Markdown (.md) export of saved links. Existing links are skipped.")
                }
                if let parsed, !parsed.categories.isEmpty {
                    Section {
                        ForEach(parsed.categories, id: \.self) { category in
                            categoryRow(category, count: count(of: category, in: parsed))
                        }
                    } header: {
                        Text("Folders")
                    } footer: {
                        Text("Each heading in the file can become a new folder inside Import, land in a folder you already have, or go straight into Import.")
                    }
                }
                Section {
                    Toggle("Save Pages Offline", isOn: $archivePages)
                } footer: {
                    Text("Saves readable text and a lead image when available, and saves Instagram, X, Reddit, and Tumblr links as full post archives. Websites are contacted during import. Anything that cannot be archived stays a bookmark.")
                }
                Section {
                        Button("Import Links") {
                            guard let parsed else { return }
                            if model.queueLinkeeperImport(
                                parsed.bookmarks,
                                archivePages: archivePages,
                                assignments: resolvedAssignments(for: parsed)
                            ) {
                                onImportStarted()
                                dismiss()
                            } else {
                                status = "An import is already running. Follow its progress in Activity."
                            }
                        }
                        .disabled(parsed?.bookmarks.isEmpty != false || !model.isUnlocked)
                    if !status.isEmpty { Text(status).font(.footnote).accessibilityIdentifier("linkeeperImportStatus") }
                }
            }
            .navigationTitle("Import Links")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
            .onAppear {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains("-ui-testing"),
                   let text = ProcessInfo.processInfo.environment["UI_TEST_LINKEEPER_EXPORT"] {
                    load(text: text, name: "Test export.md")
                    archivePages = false
                }
                #endif
            }
            .fileImporter(isPresented: $choosingFile, allowedContentTypes: [UTType(filenameExtension: "md") ?? .plainText, .plainText]) { result in
                do {
                    let url = try result.get()
                    let scoped = url.startAccessingSecurityScopedResource()
                    defer { if scoped { url.stopAccessingSecurityScopedResource() } }
                    let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
                    guard size <= 10 * 1_024 * 1_024 else {
                        status = "Choose an export smaller than 10 MB."
                        return
                    }
                    let text = try String(contentsOf: url, encoding: .utf8)
                    load(text: text, name: url.lastPathComponent)
                } catch { status = error.localizedDescription }
            }
        }
    }

    @ViewBuilder
    private func categoryRow(_ category: String, count: Int) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(category)
                Spacer()
                Text("\(count)").foregroundStyle(.secondary)
            }
            Picker("Destination", selection: destinationBinding(for: category)) {
                Text("New folder").tag(CategoryDestination.newFolder)
                Text("Import").tag(CategoryDestination.importRoot)
                ForEach(availableFolders) { folder in
                    Text(folder.name).tag(CategoryDestination.existing(folder.id))
                }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            if case .newFolder = assignments[category] ?? .newFolder(name: category) {
                TextField("Folder name", text: nameBinding(for: category))
                    .textInputAutocapitalization(.words)
                    .font(.callout)
            }
        }
        .padding(.vertical, 2)
    }

    private enum CategoryDestination: Hashable {
        case newFolder
        case importRoot
        case existing(UUID)
    }

    private func destinationBinding(for category: String) -> Binding<CategoryDestination> {
        Binding {
            switch assignments[category] ?? .newFolder(name: category) {
            case .newFolder: .newFolder
            case .importRoot: .importRoot
            case .existing(let id): .existing(id)
            }
        } set: { choice in
            switch choice {
            case .newFolder:
                assignments[category] = .newFolder(name: folderNames[category] ?? category)
            case .importRoot:
                assignments[category] = .importRoot
            case .existing(let id):
                assignments[category] = .existing(id: id)
            }
        }
    }

    private func nameBinding(for category: String) -> Binding<String> {
        Binding {
            folderNames[category] ?? category
        } set: { newValue in
            folderNames[category] = newValue
            assignments[category] = .newFolder(name: newValue)
        }
    }

    private func count(of category: String, in parsed: LinkeeperImport.Result) -> Int {
        parsed.bookmarks.count { $0.category == category }
    }

    private func resolvedAssignments(for parsed: LinkeeperImport.Result) -> [String: LinkeeperFolderAssignment] {
        var resolved: [String: LinkeeperFolderAssignment] = [:]
        for category in parsed.categories {
            resolved[category] = assignments[category] ?? .newFolder(name: category)
        }
        return resolved
    }

    private func load(text: String, name: String) {
        let result = try? LinkeeperImport.parse(text)
        parsed = result
        filename = name
        assignments = [:]
        folderNames = [:]
        for category in result?.categories ?? [] {
            assignments[category] = .newFolder(name: category)
            folderNames[category] = category
        }
        status = result?.bookmarks.isEmpty != false ? "No supported links found in this export." : ""
    }
}
