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
                } else if VaultLaunchVisibility.keepsSetupHidden(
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
                    model.errorMessage = error.localizedDescription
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
                    model.errorMessage = error.localizedDescription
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
            DragGesture(minimumDistance: 0).onChanged { _ in model.noteUserInteraction() },
            including: .all
        )
    }

    private func importReviewedMedia(
        _ lease: MediaImportLease,
        choices: [URL: MediaCompressionChoice],
        destinationFolderID: UUID?
    ) async {
        let urls = lease.urls
        let backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "Context media import")
        let idleTimerWasDisabled = UIApplication.shared.isIdleTimerDisabled
        UIApplication.shared.isIdleTimerDisabled = true
        defer {
            lease.close()
            UIApplication.shared.isIdleTimerDisabled = idleTimerWasDisabled
            if backgroundTask != .invalid { UIApplication.shared.endBackgroundTask(backgroundTask) }
        }
        var importedCount = 0
        var bytesSaved: Int64 = 0
        let ts = model.entryTransferState
        for (index, url) in urls.enumerated() {
            let name = url.lastPathComponent
            var importURL = url
            var temporaryURL: URL?
            guard let candidate = LargeMediaCompressionService.compressionCandidate(for: url) else {
                let operationID = ts.log("Preparing \(index + 1)/\(urls.count): \(name)", detail: "Importing as-is")
                let didImport = await model.importDocumentURLs([url], destinationFolderID: destinationFolderID)
                if didImport { importedCount += 1 }
                ts.complete(operationID, label: "Prepared \(name)")
                continue
            }
            let choice = choices[url] ?? .storageDefault
            guard choice != .original else {
                let operationID = ts.log("Preparing \(index + 1)/\(urls.count): \(name)", detail: "Keeping original")
                let didImport = await model.importDocumentURLs([url], destinationFolderID: destinationFolderID)
                if didImport { importedCount += 1 }
                ts.complete(operationID, label: "Prepared \(name)")
                continue
            }
            let operationID = ts.log(
                "Compressing \(index + 1)/\(urls.count): \(name)",
                detail: "\(choice.title) — \(ByteCountFormatter.string(fromByteCount: candidate.byteCount, countStyle: .file))"
            )
            do {
                let result = try await LargeMediaCompressionService.compressedURL(for: candidate, choice: choice)
                importURL = result.url
                if result.usesCompressedFile {
                    temporaryURL = result.url
                    bytesSaved += result.bytesSaved
                    ts.complete(operationID, label: "Compressed \(name)", detail: "Saved \(ByteCountFormatter.string(fromByteCount: result.bytesSaved, countStyle: .file))")
                } else {
                    ts.complete(operationID, label: "Kept \(name)", detail: "Compressed version wasn't smaller — using original")
                }
            } catch {
                ts.fail(operationID, error: error)
                model.errorMessage = "Couldn’t compress \(url.lastPathComponent): \(error.localizedDescription)"
            }

            let didImport = await model.importDocumentURLs([importURL], destinationFolderID: destinationFolderID)
            if didImport { importedCount += 1 }
            if let temporaryURL {
                try? FileManager.default.removeItem(at: temporaryURL.deletingLastPathComponent())
            }
        }
        if importedCount > 0 {
            if bytesSaved > 0 {
                model.statusMessage = "Imported \(importedCount) item\(importedCount == 1 ? "" : "s") sequentially • Saved \(ByteCountFormatter.string(fromByteCount: bytesSaved, countStyle: .file)) with compression."
            } else {
                model.statusMessage = "Imported \(importedCount) item\(importedCount == 1 ? "" : "s") sequentially."
            }
        }
    }
}

private struct MediaImportSession: Identifiable {
    let id = UUID()
    let lease: MediaImportLease
    let candidates: [LargeMediaCandidate]
    let destinationFolderID: UUID?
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
                    Text("1080p HEVC is selected by default. These buttons choose a setting; compression begins when you tap Compress & Import.")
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
                ToolbarItem(placement: .confirmationAction) { Button("Compress & Import") { importFiles(choices); dismiss() } }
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
    @State private var pin = ""
    @State private var isChecking = false
    @State private var invalidPIN = false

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
                HStack(spacing: 14) {
                    ForEach(0..<6, id: \.self) { index in
                        Circle().fill(index < pin.count ? Color.primary : Color.clear)
                            .overlay(Circle().stroke(.secondary, lineWidth: 1.5)).frame(width: 14, height: 14)
                    }
                }
                if invalidPIN { Text("Incorrect PIN").font(.footnote).foregroundStyle(.red) }
                keypad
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

    private var keypad: some View {
        Grid(horizontalSpacing: 28, verticalSpacing: 14) {
            ForEach(0..<3) { row in
                GridRow { ForEach(1...3, id: \.self) { column in digitButton(row * 3 + column) } }
            }
            GridRow {
                Button { Task { await authenticateWithFaceID() } } label: { Image(systemName: "faceid").font(.system(size: 27)) }
                    .buttonStyle(SessionPasscodeKeyStyle(isUtility: true)).accessibilityLabel("Unlock with Face ID")
                digitButton(0)
                Button { if !pin.isEmpty { pin.removeLast() } } label: { Image(systemName: "delete.backward.fill").font(.title2) }
                    .buttonStyle(SessionPasscodeKeyStyle(isUtility: true)).accessibilityLabel("Delete digit")
            }
        }
    }

    private func digitButton(_ digit: Int) -> some View {
        Button {
            guard pin.count < 6 else { return }
            pin.append(String(digit)); invalidPIN = false
            if pin.count == 6 { Task { await authenticateWithPIN() } }
        } label: { Text(String(digit)).font(.system(size: 30, weight: .medium, design: .rounded)) }
            .buttonStyle(SessionPasscodeKeyStyle())
    }

    private func authenticateWithFaceID() async {
        guard !isUITesting, VaultBiometrics.isAvailable, !isChecking else { return }
        isChecking = true
        let success = await model.authenticatePreservedSessionWithBiometrics()
        isChecking = false
        if success { authenticated() }
    }
    private func authenticateWithPIN() async {
        guard !isChecking else { return }
        isChecking = true
        let success = await model.validateSessionPIN(pin)
        isChecking = false
        if success { authenticated() } else { pin = ""; invalidPIN = true }
    }
}

private struct SessionPasscodeKeyStyle: ButtonStyle {
    var isUtility = false
    func makeBody(configuration: Configuration) -> some View {
        configuration.label.frame(width: 74, height: 74)
            .background(isUtility ? Color.clear : Color(.secondarySystemFill), in: Circle())
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

private struct SessionAuthenticationGate: ViewModifier {
    @ObservedObject var model: VaultViewModel
    func body(content: Content) -> some View {
        content.overlay {
            if model.requiresSessionAuthentication {
                SessionReauthenticationView(model: model) { model.completeSessionAuthentication() }
                    .transition(.opacity)
                    .zIndex(10_000)
            }
        }
    }
}

extension View {
    func sessionAuthenticationGate(model: VaultViewModel) -> some View {
        modifier(SessionAuthenticationGate(model: model))
    }
}

#Preview {
    ContentView(model: VaultViewModel())
}
