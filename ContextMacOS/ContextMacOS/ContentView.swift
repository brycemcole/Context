import SwiftUI

struct ContentView: View {
    @ObservedObject var model: VaultMacViewModel

    var body: some View {
        switch model.phase {
        case .idle, .locked, .choosingFolder:
            UnlockView(model: model)
                .padding(40)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        case .unlocked:
            HSplitView {
                SidebarView(model: model)
                    .frame(minWidth: 200, idealWidth: 240, maxWidth: 300)
                ItemListView(model: model)
                    .frame(minWidth: 480, maxWidth: .infinity, maxHeight: .infinity)
            }
        case .error(let message):
            VStack(spacing: 16) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 40))
                    .foregroundStyle(.orange)
                Text("Something went wrong").font(.title2)
                Text(message).foregroundStyle(.secondary)
                Button("Dismiss") {
                    model.phase = model.vaultExists ? .locked : .idle
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

struct UnlockView: View {
    @ObservedObject var model: VaultMacViewModel
    @FocusState private var passphraseFocused: Bool

    var body: some View {
        VStack(spacing: 20) {
            Image(systemName: "lock.shield.fill")
                .font(.system(size: 64))
                .foregroundStyle(.tint)
            Text("Context")
                .font(.largeTitle.bold())
            Text(model.vaultExists
                 ? "Unlock your encrypted vault"
                 : "Create a new encrypted vault")
                .foregroundStyle(.secondary)

            if let folder = model.folderURL {
                HStack(spacing: 6) {
                    Image(systemName: "folder.fill")
                    Text(folder.path).lineLimit(1).truncationMode(.middle)
                        .font(.callout).foregroundStyle(.secondary)
                }
            }

            SecureField("Passphrase or recovery code", text: $model.passphrase)
                .textFieldStyle(.roundedBorder)
                .frame(maxWidth: 320)
                .focused($passphraseFocused)
                .onSubmit { model.unlock() }

            if let status = model.statusMessage {
                Text(status).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
            }

            HStack(spacing: 12) {
                Button("Choose Folder…") { model.presentFolderChooser() }
                    .disabled(model.isBusy)
                Button(model.vaultExists ? "Unlock" : "Create Vault") {
                    model.unlock()
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isBusy || model.passphrase.isEmpty)
            }
            .frame(minWidth: 320)

            if model.isBusy {
                ProgressView().controlSize(.small)
            }
        }
        .onAppear {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
                passphraseFocused = true
            }
        }
    }
}

struct SidebarView: View {
    @ObservedObject var model: VaultMacViewModel
    @State private var selection: String?

    var body: some View {
        List(selection: $selection) {
            ForEach(model.sidebars) { entry in
                Label(entry.title, systemImage: entry.systemImage)
                    .tag(entry.id)
            }
        }
        .listStyle(.sidebar)
        .onChange(of: selection) { _, newValue in
            if let newValue {
                model.selectedEntryID = newValue
                model.selectEntry(newValue)
            }
        }
        .onAppear {
            selection = model.selectedEntryID
        }
        .onChange(of: model.sidebars.count) { _, _ in
            if selection == nil { selection = model.selectedEntryID }
        }
    }
}

struct ItemListView: View {
    @ObservedObject var model: VaultMacViewModel
    @State private var selectedEntryID: UUID?

    var body: some View {
        VStack(spacing: 0) {
            ToolbarView(model: model)
            Divider()
            if model.visibleItems.isEmpty {
                VStack(spacing: 12) {
                    Image(systemName: "tray")
                        .font(.system(size: 40))
                        .foregroundStyle(.tertiary)
                    Text("No items")
                        .font(.title3).foregroundStyle(.secondary)
                    Text("Import files to encrypt them into your vault.")
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(model.visibleItems) { entry in
                    ItemRow(entry: entry, selected: entry.id == selectedEntryID)
                        .tag(entry.id)
                        .contentShape(Rectangle())
                        .onTapGesture { selectedEntryID = entry.id }
                        .contextMenu {
                            Button("Export…") { model.exportItem(entry) }
                        }
                }
            }
            if let status = model.statusMessage {
                Divider()
                Text(status).font(.caption).foregroundStyle(.secondary)
                    .padding(.horizontal, 12).padding(.vertical, 6)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
    }
}

struct ToolbarView: View {
    @ObservedObject var model: VaultMacViewModel

    var body: some View {
        HStack(spacing: 12) {
            Text("\(model.itemCountString)")
                .font(.caption).foregroundStyle(.secondary)
            Spacer()
            Button {
                model.refreshManifest()
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .help("Re-read the vault manifest to pick up items synced from the iPhone.")
            Button {
                model.importFiles()
            } label: {
                Label("Import", systemImage: "square.and.arrow.down")
            }
            Button {
                model.lock()
            } label: {
                Label("Lock", systemImage: "lock")
            }
        }
        .padding(.horizontal, 12).padding(.vertical, 8)
    }
}

struct ItemRow: View {
    let entry: VaultEntry
    let selected: Bool

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: entry.displaySystemImage)
                .font(.system(size: 22))
                .frame(width: 34, height: 34)
                .background(RoundedRectangle(cornerRadius: 8).fill(selected ? Color.accentColor.opacity(0.18) : Color.secondary.opacity(0.12)))
                .foregroundStyle(selected ? Color.accentColor : Color.secondary)
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.originalName).font(.headline).lineLimit(1)
                Text("(entry.kind.rawValue) • (entry.displaySize) • (entry.importedAt.formatted())")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if entry.favorite {
                Image(systemName: "star.fill").foregroundStyle(.yellow)
            }
        }
        .padding(.vertical, 6)
        .background(selected ? Color.accentColor.opacity(0.12) : Color.clear)
    }
}
