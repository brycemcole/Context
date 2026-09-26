import SwiftUI
import UniformTypeIdentifiers

enum VaultLaunchVisibility {
    static func keepsSetupHidden(
        hasVault: Bool,
        isUnlocked: Bool,
        isWaitingForAutomaticUnlock: Bool
    ) -> Bool {
        hasVault && !isUnlocked && isWaitingForAutomaticUnlock
    }
}

struct ContentView: View {
    @ObservedObject var model: VaultViewModel
    @State private var isChoosingFolder = false
    @State private var isImportingDocuments = false
    @State private var isImportingMangaFolder = false
    @State private var mediaImportSession: MediaImportSession?

    var body: some View {
        NavigationStack {
            Group {
                if model.isUnlocked {
                    VaultHomeView(
                        model: model,
                        isImportingDocuments: $isImportingDocuments,
                        isImportingMangaFolder: $isImportingMangaFolder
                    )
                } else {
                    if VaultLaunchVisibility.keepsSetupHidden(
                    hasVault: model.hasVault,
                    isUnlocked: model.isUnlocked,
                    isWaitingForAutomaticUnlock: model.isWaitingForAutomaticUnlock
                ) {
                    // Keep normal launch visually neutral while device-only
                    // automatic unlock finishes. Setup appears only after a
                    // genuine unlock failure, never as an intermediate frame.
                    Color(.systemBackground)
                        .ignoresSafeArea()
                        .accessibilityHidden(true)
                    } else {
                        VaultSetupView(
                            model: model,
                            isChoosingFolder: $isChoosingFolder
                        )
                    }
                }
            }
        }
        .fileImporter(
            isPresented: $isChoosingFolder,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            do {
                guard let url = try result.get().first else {
                    return
                }
                model.useExternalFolder(url)
            } catch {
                model.errorMessage = error.localizedDescription
            }
        }
        .fileImporter(
            isPresented: $isImportingDocuments,
            allowedContentTypes: [.item],
            allowsMultipleSelection: true
        ) { result in
            Task {
                do {
                    let lease = MediaImportLease(urls: try result.get())
                    let urls = lease.urls
                    let destinationFolderID = model.selectedFolderID
                    let videoCandidates = urls.compactMap { LargeMediaCompressionService.compressionCandidate(for: $0) }
                    if videoCandidates.contains(where: { $0.byteCount >= LargeMediaCompressionService.reviewThreshold }) {
                        mediaImportSession = MediaImportSession(
                            lease: lease,
                            candidates: videoCandidates,
                            destinationFolderID: destinationFolderID
                        )
                    } else {
                        let defaults = Dictionary(uniqueKeysWithValues: videoCandidates.map { ($0.url, MediaCompressionChoice.storageDefault) })
                        await importReviewedMedia(lease, choices: defaults, destinationFolderID: destinationFolderID)
                    }
                } catch {
                    model.recordImportFailure(error)
                }
            }
        }
        .fileImporter(
            isPresented: $isImportingMangaFolder,
            allowedContentTypes: [.folder],
            allowsMultipleSelection: false
        ) { result in
            Task {
                do {
                    guard let folder = try result.get().first else { return }
                    await model.importMangaFolder(folder)
                } catch {
                    model.recordImportFailure(error, label: "Manga import failed")
                }
            }
        }
        .alert("Context", isPresented: Binding(
            get: { model.errorMessage != nil },
            set: { if !$0 { model.errorMessage = nil } }
        )) {
            Button("OK", role: .cancel) {
                model.errorMessage = nil
            }
        } message: {
            Text(model.errorMessage ?? "")
        }
        .sheet(item: $mediaImportSession) { session in
            LargeMediaImportReview(candidates: session.candidates) { choices in
                mediaImportSession = nil
                Task {
                    await importReviewedMedia(
                        session.lease,
                        choices: choices,
                        destinationFolderID: session.destinationFolderID
                    )
                }
            } cancel: {
                session.lease.close()
                mediaImportSession = nil
            }
        }
        .task {
            LargeMediaCompressionService.cleanupAbandonedWork()
            await Task.yield()
            await model.applicationDidBecomeActive()
        }
        // Resets the idle-lock countdown. Attached once at the root so it
        // observes activity without any individual control opting in.
        .simultaneousGesture(
            TapGesture().onEnded { model.noteUserInteraction() }
                .simultaneously(with: DragGesture(minimumDistance: 10).onChanged { _ in model.noteUserInteraction() }),
            including: .all
        )
        // Idle lock and Shortcuts "lock" both set this; without the overlay the
        // vault stayed on screen after it was supposed to re-lock.
        .overlay {
            if model.requiresSessionAuthentication {
                SessionReauthenticationView(model: model) {
                    model.completeSessionAuthentication()
                }
                .transition(.opacity)
                .zIndex(10_000)
            }
        }
        .animation(.easeOut(duration: 0.2), value: model.requiresSessionAuthentication)
        .sheet(isPresented: Binding(
            get: { model.isRecoveryCodeCheckPresented && model.isUnlocked && !model.requiresSessionAuthentication },
            set: { if !$0 { model.postponeRecoveryCodeCheck() } }
        )) {
            RecoveryCodeCheckView(model: model) { model.isRecoveryCodeCheckPresented = false }
        }
    }

    private func importReviewedMedia(
        _ lease: MediaImportLease,
        choices: [URL: MediaCompressionChoice],
        destinationFolderID: UUID?
    ) async {
        let urls = lease.urls
        // Without an expiration handler UIKit kills the process outright when
        // the background seconds run out — with a multi-GB file the import
        // always outlives them if the user leaves the app, so the expiration
        // has to cancel the work instead of letting the app be terminated.
        let runningImport = ImportTaskReference()
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Context media import") {
            runningImport.task?.cancel()
        }
        let idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            lease.close()
            runningImport.task = nil
            UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
            if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
        }
        model.beginMediaImportBatch()
        defer { model.endMediaImportBatch() }
        let task = Task {
            _ = await model.importDocumentURLs(
                urls,
                destinationFolderID: destinationFolderID,
                compressionChoices: choices
            )
        }
        runningImport.task = task
        await task.value
    }
}

private struct MediaImportSession: Identifiable {
    let id = UUID()
    let lease: MediaImportLease
    let candidates: [LargeMediaCandidate]
    let destinationFolderID: UUID?
}

/// Lets the background-task expiration handler reach the in-flight import.
/// UIKit invokes the handler on the main queue after the task has been
/// stored, so the unsynchronized read/write is ordered in practice.
private final class ImportTaskReference: @unchecked Sendable {
    var task: Task<Void, Never>?
}

private struct LargeMediaImportReview: View {
    @Environment(\.dismiss) private var dismiss
    let candidates: [LargeMediaCandidate]
    let importFiles: ([URL: MediaCompressionChoice]) -> Void
    let cancel: () -> Void
    @State private var choices: [URL: MediaCompressionChoice]

    init(candidates: [LargeMediaCandidate], importFiles: @escaping ([URL: MediaCompressionChoice]) -> Void, cancel: @escaping () -> Void) {
        self.candidates = candidates
        self.importFiles = importFiles
        self.cancel = cancel
        _choices = State(initialValue: Dictionary(uniqueKeysWithValues: candidates.map { ($0.url, .storageDefault) }))
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    choiceButton("Use 1080p for All", choice: .fullHD)
                    choiceButton("Use 720p for All", choice: .HD)
                    choiceButton("Keep All Originals", choice: .original)
                } footer: {
                    Text("Originals import first. Videos then compress in the background while you browse. Unfinished compression resumes when Context is open.")
                }
                Section("Videos") {
                    ForEach(candidates) { candidate in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(candidate.name).font(.headline).lineLimit(2)
                            Picker("Storage Quality", selection: choiceBinding(for: candidate)) {
                                ForEach(MediaCompressionChoice.allCases) { choice in Text(choice.title).tag(choice) }
                            }
                            .pickerStyle(.segmented)
                            let choice = choices[candidate.url] ?? .storageDefault
                            Text(sizeSummary(candidate, choice: choice))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 5)
                    }
                }
            }
            .navigationTitle("Review Video Storage")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { cancel(); dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("Import All") { importFiles(choices); dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
    }

    private func choiceBinding(for candidate: LargeMediaCandidate) -> Binding<MediaCompressionChoice> {
        Binding(get: { choices[candidate.url] ?? .storageDefault }, set: { choices[candidate.url] = $0 })
    }
    private func choiceButton(_ title: String, choice: MediaCompressionChoice) -> some View {
        Button { applyToAll(choice) } label: {
            Label(title, systemImage: candidates.allSatisfy { choices[$0.url] == choice } ? "checkmark.circle.fill" : "circle")
        }
    }
    private func applyToAll(_ choice: MediaCompressionChoice) { for candidate in candidates { choices[candidate.url] = choice } }
    private func sizeSummary(_ candidate: LargeMediaCandidate, choice: MediaCompressionChoice) -> String {
        let original = ByteCountFormatter.string(fromByteCount: candidate.byteCount, countStyle: .file)
        guard choice != .original else { return "Keep \(original)" }
        let estimated = candidate.estimatedBytes(for: choice)
        let saved = max(0, candidate.byteCount - estimated)
        return "\(original) → about \(ByteCountFormatter.string(fromByteCount: estimated, countStyle: .file)) • save about \(ByteCountFormatter.string(fromByteCount: saved, countStyle: .file))"
    }
}

struct SessionReauthenticationView: View {
    @ObservedObject var model: VaultViewModel
    let authenticated: () -> Void
    @State private var code = ""
    @State private var isChecking = false
    @State private var invalidCode = false
    @State private var isEnteringCode = false

    private var isUITesting: Bool {
        ProcessInfo.processInfo.arguments.contains("-ui-testing") || ProcessInfo.processInfo.arguments.contains("-ui-testing-content")
    }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            VStack(spacing: 22) {
                Spacer()
                Image(systemName: "lock.fill").font(.system(size: 46, weight: .semibold)).foregroundStyle(.tint)
                Text("Unlock Context").font(.largeTitle.bold())
                Text("Authenticate to resume exactly where you left off.")
                    .font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
                Button { Task { await authenticateWithFaceID() } } label: {
                    Label("Unlock with Face ID", systemImage: "faceid").frame(maxWidth: 320)
                }
                .buttonStyle(.glassProminent)
                if isEnteringCode {
                    TextField("Recovery code", text: $code)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .privacySensitive()
                        .submitLabel(.go)
                        .onSubmit { Task { await authenticateWithRecoveryCode() } }
                        .padding(12)
                        .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                        .frame(maxWidth: 320)
                    if invalidCode { Text("Incorrect recovery code").font(.footnote).foregroundStyle(.red) }
                } else {
                    Button("Use Recovery Code") { isEnteringCode = true }
                }
                if isUITesting {
                    Button("Unlock Session") { authenticated() }
                        .accessibilityLabel("Unlock Session")
                }
                Spacer()
                Text("Your open media and reading position are preserved.").font(.footnote).foregroundStyle(.secondary)
            }
            .padding(.horizontal, 28).padding(.vertical, 18)
            if isChecking { Color.black.opacity(0.06).ignoresSafeArea(); ProgressView().controlSize(.large) }
        }
        .task { await authenticateWithFaceID() }
    }

    private func authenticateWithFaceID() async {
        guard !isUITesting, !isChecking else { return }
        isChecking = true
        let success = await model.authenticatePreservedSessionWithBiometrics()
        isChecking = false
        if success { authenticated() }
    }
    private func authenticateWithRecoveryCode() async {
        guard !isChecking, !code.isEmpty else { return }
        isChecking = true
        let success = await model.validateSessionRecoveryCode(code)
        isChecking = false
        if success { authenticated() } else { code = ""; invalidCode = true }
    }
}

#Preview {
    ContentView(model: VaultViewModel())
}
