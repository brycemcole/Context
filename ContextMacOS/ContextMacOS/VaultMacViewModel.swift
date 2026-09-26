import AppKit
import CryptoKit
import Foundation
import SwiftUI

/// A macOS-side view model for the Context vault. It deliberately keeps the
/// vault logic thin and delegates all on-disk format work to MacVaultStore,
/// which reuses the iOS vault's crypto/models to keep files interoperable.
@MainActor
final class VaultMacViewModel: ObservableObject {
    enum Phase: Equatable {
        case idle
        case choosingFolder
        case locked
        case unlocked
        case error(String)
    }

    @Published var phase: Phase = .idle
    @Published var folderURL: URL?
    @Published var vaultExists = false
    @Published var manifest: VaultManifest?
    @Published var selectedFolderID: UUID?
    @Published var passphrase = ""
    @Published var isBusy = false
    @Published var statusMessage: String?

    @Published var sidebars: [SidebarEntry] = []
    @Published var visibleItems: [VaultEntry] = []

    private var key: SymmetricKey?
    private var config: VaultConfig?

    private enum UserDefaultsKey {
        static let lastFolder = "mac.vault.lastFolder"
    }

    /// The iCloud container that the iOS Context app uses
    /// (iCloud.com.bryce.vault / Documents/Vault). The macOS companion resolves
    /// the same path so it opens the same encrypted vault by default. On a
    /// signed, sandboxed build this needs the iCloud entitlement; when running
    /// unsigned locally the file is still readable from the Mobile Documents
    /// path on disk.
    static func defaultICloudVaultURL() -> URL? {
        if let container = FileManager.default.url(
            forUbiquityContainerIdentifier: "iCloud.com.bryce.vault"
        ) {
            return container
                .appendingPathComponent("Documents", isDirectory: true)
                .appendingPathComponent("Vault", isDirectory: true)
        }
        let home = FileManager.default.homeDirectoryForCurrentUser
        let candidate = home
            .appendingPathComponent(
                "Library/Mobile Documents/iCloud~com~bryce~vault/Documents/Vault",
                isDirectory: true
            )
        return FileManager.default.fileExists(atPath: candidate.path) ? candidate : nil
    }

    var isUnlocked: Bool { key != nil && manifest != nil }

    var itemCountString: String {
        guard let manifest else { return "" }
        let count = manifest.entries.filter { $0.deletedAt == nil }.count
        let suffix = count == 1 ? "" : "s"
        return "\(count) item\(suffix)"
    }

    /// The sidebar item currently selected. Kept as the source of truth for the
    /// item list rather than hard-coding "All" each time the sidebar rebuilds.
    @Published var selectedEntryID: String = "all"

    init() {
        // Prefer the iCloud Context vault so the desktop app manages the same
        // files as the iPhone app. Fall back to the last-used folder.
        if let iCloud = Self.defaultICloudVaultURL() {
            selectFolder(iCloud)
        } else if let path = UserDefaults.standard.string(forKey: UserDefaultsKey.lastFolder) {
            let url = URL(fileURLWithPath: path, isDirectory: true)
            if FileManager.default.fileExists(atPath: url.path) {
                folderURL = url
                vaultExists = MacVaultStore.vaultExists(in: url)
                if vaultExists {
                    phase = .locked
                } else {
                    phase = .idle
                }
            }
        }
    }

    // MARK: - Folder / unlock

    func presentFolderChooser() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Choose Vault Folder"
        panel.message = "Select the folder that contains your Context vault (vault.config.json)."
        panel.begin { [weak self] response in
            guard let self, response == .OK, let url = panel.url else { return }
            self.selectFolder(url)
        }
    }

    func selectFolder(_ url: URL) {
        folderURL = url
        UserDefaults.standard.set(url.path, forKey: UserDefaultsKey.lastFolder)
        vaultExists = MacVaultStore.vaultExists(in: url)
        if vaultExists {
            phase = .locked
            statusMessage = "Vault found. Enter your passphrase or recovery code to unlock."
        } else {
            phase = .idle
            statusMessage = "This folder is not a Context vault yet. Set a passphrase to create one."
        }
    }

    func unlock() {
        guard let folderURL else { return }
        guard vaultExists else { createVault(); return }
        let passphrase = passphrase
        isBusy = true
        Task {
            do {
                let result = try await Task.detached {
                    try MacVaultStore.unlockVault(in: folderURL, passphrase: passphrase)
                }.value
                self.applyUnlock(result.1, manifest: result.2, config: result.0)
            } catch {
                self.phase = .error(error.localizedDescription)
            }
            self.isBusy = false
        }
    }

    func createVault() {
        guard let folderURL else { return }
        let passphrase = passphrase
        isBusy = true
        Task {
            do {
                _ = try await Task.detached {
                    try MacVaultStore.createVault(in: folderURL, passphrase: passphrase)
                }.value
                let result = try MacVaultStore.unlockVault(in: folderURL, passphrase: passphrase)
                self.applyUnlock(result.1, manifest: result.2, config: result.0)
            } catch {
                self.phase = .error(error.localizedDescription)
            }
            self.isBusy = false
        }
    }

    private func applyUnlock(_ key: SymmetricKey, manifest: VaultManifest, config: VaultConfig) {
        self.key = key
        self.manifest = manifest
        self.config = config
        self.phase = .unlocked
        self.passphrase = ""
        rebuildSidebar()
        statusMessage = nil
    }

    func lock() {
        key = nil
        config = nil
        manifest = nil
        sidebars = []
        visibleItems = []
        passphrase = ""
        statusMessage = "Vault locked."
        phase = vaultExists ? .locked : .idle
    }

    /// Re-reads the manifest from disk so the Mac app reflects items added by
    /// the iPhone app (for example via iCloud sync) while this window is open.
    func refreshManifest() {
        guard let folderURL, let key, let manifest else { return }
        do {
            let refreshed = try MacVaultStore.reloadManifest(in: folderURL, key: key)
            self.manifest = refreshed
            self.rebuildSidebar()
            self.selectEntry(self.selectedEntryID)
        } catch {
            // Keep the current manifest if a transient iCloud read fails.
            _ = manifest
        }
    }

    // MARK: - Sidebar + item filtering

    func rebuildSidebar() {
        guard let manifest else { return }
        let folders = manifest.folders ?? []
        var entries: [SidebarEntry] = []
        entries.append(SidebarEntry(id: "all", title: "All Items", systemImage: "tray.full", isFolder: false))
        entries.append(SidebarEntry(id: "favorites", title: "Favorites", systemImage: "star", isFolder: false))
        // Top-level folders (parentID nil) only.
        let topLevel = folders.filter { $0.parentID == nil }
            .sorted { $0.sortIndex ?? Int.max < ($1.sortIndex ?? Int.max) }
        for folder in topLevel {
            entries.append(SidebarEntry(id: folder.id.uuidString, title: folder.name, systemImage: folder.displayIconName, isFolder: true, folderID: folder.id))
        }
        sidebars = entries
        // By default show All Items if nothing selected.
        selectEntry(selectedEntryID)
    }

    func selectEntry(_ id: String) {
        guard let manifest else { return }
        selectedFolderID = nil
        let entries = manifest.entries.filter { $0.deletedAt == nil }
        switch id {
        case "all":
            visibleItems = entries
        case "favorites":
            visibleItems = entries.filter { $0.favorite }
        default:
            if let folderID = UUID(uuidString: id),
               let folder = (manifest.folders ?? []).first(where: { $0.id == folderID }) {
                selectedFolderID = folder.id
                visibleItems = entries.filter { $0.folderID == folder.id }
            }
        }
    }

    // MARK: - Import / export

    func importFiles() {
        guard let folderURL, let key, let manifest else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.canChooseFiles = true
        panel.prompt = "Import"
        panel.message = "Choose files to encrypt into your vault."
        panel.begin { [weak self] response in
            guard let self, response == .OK else { return }
            let urls = panel.urls
            isBusy = true
            let destinationID = self.selectedFolderID
            Task {
                do {
                    let imported = try await Task.detached {
                        var newManifest = manifest
                        var count = 0
                        for url in urls {
                            newManifest = try MacVaultStore.importFile(
                                at: url,
                                folderURL: folderURL,
                                key: key,
                                currentManifest: newManifest,
                                destinationFolderID: destinationID
                            )
                            count += 1
                        }
                        return (manifest: newManifest, count: count)
                    }.value
                    self.manifest = imported.manifest
                    let suffix = imported.count == 1 ? "" : "s"
                    self.statusMessage = "Imported \(imported.count) item\(suffix)."
                    self.rebuildSidebar()
                    self.selectEntry(self.selectedEntryID)
                } catch {
                    self.phase = .error(error.localizedDescription)
                }
                self.isBusy = false
            }
        }
    }

    func exportItem(_ entry: VaultEntry) {
        guard let folderURL, let key else { return }
        let panel = NSSavePanel()
        panel.nameFieldStringValue = entry.originalName
        panel.prompt = "Export"
        panel.message = "Decrypt and save a copy of \(entry.originalName)."
        panel.begin { [weak self] response in
            guard let self, response == .OK, let dest = panel.url else { return }
            isBusy = true
            Task {
                do {
                    try await Task.detached {
                        try MacVaultStore.decryptToFile(entry: entry, in: folderURL, key: key, to: dest)
                    }.value
                    self.statusMessage = "Exported \(entry.originalName)."
                } catch {
                    self.phase = .error(error.localizedDescription)
                }
                self.isBusy = false
            }
        }
    }

}

struct SidebarEntry: Identifiable {
    let id: String
    let title: String
    let systemImage: String
    let isFolder: Bool
    var folderID: UUID?
}
