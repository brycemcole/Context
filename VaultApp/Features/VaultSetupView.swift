import SwiftUI
import UniformTypeIdentifiers

struct VaultSetupView: View {
    @ObservedObject var model: VaultViewModel
    @Binding var isChoosingFolder: Bool
    @State private var code = ""
    @State private var isEnteringCode = false
    @FocusState private var codeFocused: Bool

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()

            VStack(spacing: 0) {
                Spacer(minLength: 30)

                Image(systemName: model.hasVault ? "faceid" : "lock.badge.clock.fill")
                    .font(.system(size: 48, weight: .semibold))
                    .foregroundStyle(.tint)
                    .frame(height: 70)

                Text(title)
                    .font(.title.bold())
                    .padding(.top, 12)

                Text(subtitle)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.top, 8)

                if model.folderURL == nil {
                    ProgressView()
                        .controlSize(.large)
                        .padding(.top, 30)

                    VStack(spacing: 12) {
                        Button {
                            model.useICloudStorage()
                        } label: {
                            Label("Try iCloud Drive Again", systemImage: "arrow.clockwise.icloud")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.glassProminent)

                        GlassEffectContainer(spacing: 12) {
                            HStack(spacing: 12) {
                                Button {
                                    isChoosingFolder = true
                                } label: {
                                    Label("Choose Folder", systemImage: "folder")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.glass)

                                Button {
                                    model.useAppStorage()
                                } label: {
                                    Label("On This Device", systemImage: "iphone")
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.glass)
                            }
                        }
                    }
                    .padding(.top, 28)

                    Text("You can move to another storage location later. Context encrypts files before writing them anywhere.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.top, 8)
                } else if model.hasVault {
                    unlockControls
                        .frame(maxWidth: 360)
                        .padding(.top, 34)
                } else {
                    Button {
                        model.createVault()
                    } label: {
                        Label("Create Encrypted Storage", systemImage: "lock.shield")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.glassProminent)
                    .disabled(model.isBusy)
                    .frame(maxWidth: 360)
                    .padding(.top, 34)
                }

                Spacer(minLength: 24)

                Text(storageFooter)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 22)
                    .padding(.bottom, 14)
            }
            .padding(.horizontal, 28)

            if model.isBusy {
                Color.black.opacity(0.08).ignoresSafeArea()
                ProgressView().controlSize(.large)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: model.errorMessage) { _, error in
            if error != nil { code = "" }
        }
    }

    private var title: String {
        if model.folderURL == nil { return "Connecting to iCloud" }
        if model.hasVault { return "Unlock Context" }
        return "Create Encrypted Storage"
    }

    private var subtitle: String {
        if model.folderURL == nil { return "Your encrypted storage needs iCloud Drive." }
        if model.hasVault { return "Use Face ID, or enter your recovery code." }
        return "Face ID will unlock it. You’ll get a recovery code as the backup way in."
    }

    private var storageFooter: String {
        switch model.storageKind {
        case .iCloudContainer: "Encrypted locally first • iCloud sync later"
        case .appContainer: "Encrypted on this device"
        case .externalFolder: "Encrypted in your chosen folder"
        case nil: "No storage location is connected"
        }
    }

    private var unlockControls: some View {
        VStack(spacing: 14) {
            Button {
                Task { await model.unlockWithFaceID() }
            } label: {
                Label("Unlock with Face ID", systemImage: "faceid")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.glassProminent)
            .disabled(model.isBusy)

            if isEnteringCode {
                TextField("Recovery code", text: $code)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.characters)
                    .autocorrectionDisabled()
                    .privacySensitive()
                    .focused($codeFocused)
                    .submitLabel(.go)
                    .onSubmit(submitCode)
                    .padding(12)
                    .background(Color(.secondarySystemFill), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityIdentifier("setup.recoveryCode")
                Button("Unlock", action: submitCode)
                    .disabled(code.isEmpty || model.isBusy)
            } else {
                Button("Use Recovery Code") {
                    isEnteringCode = true
                    codeFocused = true
                }
            }
        }
    }

    private func submitCode() {
        let submitted = code
        code = ""
        model.unlock(code: submitted)
    }
}

/// Makes the user prove they hold the recovery code before Context relies on
/// it. For a vault that still stores a PIN-wrapped key, confirming is what
/// deletes that key.
struct RecoveryCodeCheckView: View {
    @ObservedObject var model: VaultViewModel
    let finished: () -> Void
    @State private var typedCode = ""
    @State private var isWorking = false
    @State private var failureMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(explanation)
                        .font(.subheadline)
                }

                if let code = model.recoveryCode {
                    Section {
                        Text(code)
                            .font(.system(.body, design: .monospaced, weight: .semibold))
                            .textSelection(.enabled)
                            .privacySensitive()
                            .accessibilityLabel("Recovery code \(code)")
                        Button {
                            UIPasteboard.general.setItems(
                                [[UTType.plainText.identifier: code]],
                                options: [.localOnly: true, .expirationDate: Date().addingTimeInterval(120)]
                            )
                        } label: {
                            Label("Copy for 2 Minutes", systemImage: "doc.on.doc")
                        }
                    } header: {
                        Text("Your Recovery Code")
                    } footer: {
                        Text("Write it down or store it in a password manager. Context shows it only now.")
                    }
                } else {
                    Section {
                        Button {
                            Task {
                                isWorking = true
                                failureMessage = nil
                                _ = await model.generateRecoveryCode()
                                isWorking = false
                            }
                        } label: {
                            Label("Create a New Recovery Code", systemImage: "key.horizontal")
                        }
                        .disabled(isWorking)
                    } footer: {
                        Text("Lost your code? A new one replaces it, and the old code stops working.")
                    }
                }

                Section("Type It to Confirm") {
                    TextField("XXXXX-XXXXX-XXXXX-XXXXX", text: $typedCode)
                        .font(.system(.body, design: .monospaced))
                        .textInputAutocapitalization(.characters)
                        .autocorrectionDisabled()
                        .privacySensitive()
                        .accessibilityIdentifier("security.recoveryCode.confirm")
                }

                if let failureMessage {
                    Section {
                        Text(failureMessage).foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle("Recovery Code")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if model.hasRetirablePIN {
                    ToolbarItem(placement: .cancellationAction) {
                        Button("Later") {
                            model.postponeRecoveryCodeCheck()
                            finished()
                        }
                        .disabled(isWorking)
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Confirm") {
                        Task {
                            isWorking = true
                            failureMessage = nil
                            if await model.confirmRecoveryCode(typedCode) {
                                finished()
                            } else {
                                failureMessage = model.takeErrorMessage()
                            }
                            isWorking = false
                        }
                    }
                    .disabled(typedCode.filter { $0.isLetter || $0.isNumber }.count != 20 || isWorking)
                }
            }
        }
        .interactiveDismissDisabled()
    }

    private var explanation: String {
        if model.hasRetirablePIN {
            return "Face ID now unlocks Context. Your old six-digit PIN is still stored next to your encrypted files, where anyone who copies them could guess it within hours. Confirm your recovery code to delete it."
        }
        return "Face ID unlocks Context on this iPhone. The recovery code is the only other way in: after reinstalling, on a new device, on your Mac, or if your Face ID changes. Context cannot recover it for you."
    }
}

#Preview {
    VaultSetupView(model: VaultViewModel(), isChoosingFolder: .constant(false))
}
