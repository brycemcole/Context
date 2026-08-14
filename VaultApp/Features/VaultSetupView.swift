import SwiftUI

struct VaultSetupView: View {
    @ObservedObject var model: VaultViewModel
    @Binding var isChoosingFolder: Bool
    @State private var pin = ""
    @State private var firstPIN: String?
    @State private var isSubmitting = false

    private var isConfirming: Bool { firstPIN != nil }

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()

            VStack(spacing: 0) {
                Spacer(minLength: 30)

                Image(systemName: model.hasVault ? "lock.fill" : "lock.badge.clock.fill")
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
                } else {
                    HStack(spacing: 14) {
                        ForEach(0..<6, id: \.self) { index in
                            Circle()
                                .fill(index < pin.count ? Color.primary : Color.clear)
                                .overlay(Circle().stroke(.secondary, lineWidth: 1.5))
                                .frame(width: 14, height: 14)
                        }
                    }
                    .padding(.top, 34)
                    .accessibilityLabel("\(pin.count) of 6 digits entered")

                    Spacer(minLength: 24)

                    keypad
                        .frame(maxWidth: 360)
                }

                Text(storageFooter)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .padding(.top, 22)
                    .padding(.bottom, 14)
            }
            .padding(.horizontal, 28)

            if isSubmitting {
                Color.black.opacity(0.08).ignoresSafeArea()
                ProgressView().controlSize(.large)
            }
        }
        .toolbar(.hidden, for: .navigationBar)
        .onChange(of: model.errorMessage) { _, error in
            if error != nil { pin = "" }
        }
    }

    private var title: String {
        if model.folderURL == nil { return "Connecting to iCloud" }
        if model.hasVault { return "Enter Storage PIN" }
        return isConfirming ? "Confirm Your PIN" : "Create a Storage PIN"
    }

    private var subtitle: String {
        if model.folderURL == nil { return "Your encrypted storage needs iCloud Drive." }
        if model.hasVault { return "Enter your six-digit PIN to unlock." }
        return isConfirming
            ? "Enter the same six digits again."
            : "This PIN protects your encrypted files."
    }

    private var storageFooter: String {
        switch model.storageKind {
        case .iCloudContainer: "Encrypted locally first • iCloud sync later"
        case .appContainer: "Encrypted on this device"
        case .externalFolder: "Encrypted in your chosen folder"
        case nil: "No storage location is connected"
        }
    }

    private var keypad: some View {
        Grid(horizontalSpacing: 28, verticalSpacing: 14) {
            ForEach(0..<3) { row in
                GridRow {
                    ForEach(1...3, id: \.self) { column in
                        digitButton(row * 3 + column)
                    }
                }
            }
            GridRow {
                Color.clear.frame(width: 74, height: 74)
                digitButton(0)
                Button { if !pin.isEmpty { pin.removeLast() } } label: {
                    Image(systemName: "delete.backward.fill").font(.title2)
                }
                .buttonStyle(PasscodeKeyStyle(isUtility: true))
                .accessibilityLabel("Delete digit")
            }
        }
    }

    private func digitButton(_ digit: Int) -> some View {
        Button {
            guard pin.count < 6 else { return }
            pin.append(String(digit))
            if pin.count == 6 { submitPIN() }
        } label: {
            Text(String(digit)).font(.system(size: 30, weight: .medium, design: .rounded))
        }
        .buttonStyle(PasscodeKeyStyle())
    }

    private func submitPIN() {
        let submitted = pin
        if model.hasVault {
            isSubmitting = true
            model.unlock(passphrase: submitted)
            isSubmitting = false
            if !model.isUnlocked { pin = "" }
        } else if let firstPIN {
            isSubmitting = true
            model.createVault(passphrase: firstPIN, confirmation: submitted)
            isSubmitting = false
            if !model.isUnlocked {
                self.firstPIN = nil
                pin = ""
            }
        } else {
            firstPIN = submitted
            pin = ""
        }
    }
}

private struct PasscodeKeyStyle: ButtonStyle {
    var isUtility = false

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(.primary)
            .frame(width: 74, height: 74)
            .background(isUtility ? Color.clear : Color(.secondarySystemFill), in: Circle())
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

#Preview {
    VaultSetupView(model: VaultViewModel(), isChoosingFolder: .constant(false))
}
