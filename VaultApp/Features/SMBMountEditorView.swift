import SwiftUI

struct SMBMountEditorView: View {
    @Environment(\.dismiss) private var dismiss
    let existing: SMBMount?
    let save: (SMBMount, String?) throws -> Void
    let testConnection: (SMBMount, String?) async throws -> Void

    @State private var displayName: String
    @State private var address: String
    @State private var username: String
    @State private var domain: String
    @State private var password = ""
    @State private var requiresEncryption: Bool
    @State private var errorMessage: String?
    @State private var isConnecting = false
    @State private var showAdvanced = false

    init(
        existing: SMBMount?,
        save: @escaping (SMBMount, String?) throws -> Void,
        testConnection: @escaping (SMBMount, String?) async throws -> Void
    ) {
        self.existing = existing
        self.save = save
        self.testConnection = testConnection
        _displayName = State(initialValue: existing?.displayName ?? "")
        _address = State(initialValue: existing?.address ?? "")
        _username = State(initialValue: existing?.username ?? "")
        _domain = State(initialValue: existing?.domain ?? "")
        _requiresEncryption = State(initialValue: existing?.requiresEncryption ?? true)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("smb://server/share/folder", text: $address)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .textContentType(.URL)
                        .accessibilityIdentifier("SMB Address")
                } header: {
                    Text("Server Address")
                } footer: {
                    Text("Use the same format as Files, for example smb://192.168.1.20/Files/Anime. For one address that also works away from home, run Tailscale on both devices and use the Mac’s MagicDNS name here.")
                }

                Section {
                    TextField("Username", text: $username)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("SMB Username")
                    SecureField(existing == nil ? "Password" : "New password (leave blank to keep)", text: $password)
                        .textContentType(.password)
                        .accessibilityIdentifier("SMB Password")
                } header: {
                    Text("Login")
                } footer: {
                    Text("The password is stored only in this device’s Keychain. Context reconnects without asking you to sign in again.")
                }

                Section {
                    DisclosureGroup("Advanced", isExpanded: $showAdvanced) {
                        TextField("Name (optional)", text: $displayName)
                            .textInputAutocapitalization(.words)
                            .accessibilityIdentifier("SMB Name")
                        TextField("Windows domain (optional)", text: $domain)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .accessibilityIdentifier("SMB Domain")
                        Toggle("Require SMB 3 Encryption", isOn: $requiresEncryption)
                    }
                }

                if let errorMessage {
                    Section {
                        Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                            .foregroundStyle(.red)
                    }
                }
            }
            .navigationTitle(existing == nil ? "Connect SMB Folder" : "Edit SMB Folder")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isConnecting ? "Connecting…" : (existing == nil ? "Connect" : "Save & Reconnect")) {
                        Task { await connectAndSave() }
                    }
                        .fontWeight(.semibold)
                        .disabled(!isValid || isConnecting)
                }
            }
        }
        .presentationDetents([.large])
    }

    private var isValid: Bool {
        (try? SMBMount.parseAddress(address)) != nil
    }

    private func connectAndSave() async {
        isConnecting = true
        errorMessage = nil
        defer { isConnecting = false }
        let parsed: SMBMount.ParsedAddress
        do { parsed = try SMBMount.parseAddress(address) }
        catch { errorMessage = error.localizedDescription; return }
        let resolvedName = displayName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? parsed.suggestedDisplayName
            : displayName
        let mount = SMBMount(
            id: existing?.id ?? UUID(),
            displayName: resolvedName,
            server: parsed.server,
            share: parsed.share,
            rootPath: parsed.rootPath,
            username: username.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? (parsed.username ?? "") : username,
            domain: domain,
            requiresEncryption: requiresEncryption,
            createdAt: existing?.createdAt ?? Date()
        )
        let suppliedPassword: String? = existing == nil || !password.isEmpty ? password : nil
        do {
            try await testConnection(mount, suppliedPassword)
            try save(mount, suppliedPassword)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
