import Foundation

struct VaultFileAccess {
    private enum DefaultsKey {
        static let storageKind = "vault.storage.kind"
        static let bookmark = "vault.storage.bookmark"
    }

    static func appContainerURL() throws -> URL {
        let documents = try FileManager.default.url(
            for: .documentDirectory,
            in: .userDomainMask,
            appropriateFor: nil,
            create: true
        )
        let vault = documents.appendingPathComponent("Vault", isDirectory: true)
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        return vault
    }

    static func saveAppContainerLocation(defaults: UserDefaults = .standard) throws -> URL {
        let url = try appContainerURL()
        defaults.set(VaultStorageKind.appContainer.rawValue, forKey: DefaultsKey.storageKind)
        defaults.removeObject(forKey: DefaultsKey.bookmark)
        return url
    }

    static func saveICloudContainerLocation(defaults: UserDefaults = .standard) throws -> URL {
        let vault = try iCloudContainerURL()
        try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
        defaults.set(VaultStorageKind.iCloudContainer.rawValue, forKey: DefaultsKey.storageKind)
        defaults.removeObject(forKey: DefaultsKey.bookmark)
        return vault
    }

    /// Returns the encrypted iCloud mirror location without making it the
    /// app's working directory. Imports and edits should land in local app
    /// storage first; the sync worker copies this mirror in the background.
    static func iCloudContainerURL() throws -> URL {
        guard let container = FileManager.default.url(
            forUbiquityContainerIdentifier: "iCloud.com.bryce.vault"
        ) else {
            throw VaultError.iCloudUnavailable
        }

        return container
            .appendingPathComponent("Documents", isDirectory: true)
            .appendingPathComponent("Vault", isDirectory: true)
    }

    static func saveExternalLocation(_ url: URL, defaults: UserDefaults = .standard) throws -> URL {
        let didAccess = url.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                url.stopAccessingSecurityScopedResource()
            }
        }

        let bookmark = try url.bookmarkData(
            options: [],
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )
        defaults.set(VaultStorageKind.externalFolder.rawValue, forKey: DefaultsKey.storageKind)
        defaults.set(bookmark, forKey: DefaultsKey.bookmark)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    static func restoreSavedLocation(defaults: UserDefaults = .standard) throws -> URL? {
        guard let rawKind = defaults.string(forKey: DefaultsKey.storageKind),
              let kind = VaultStorageKind(rawValue: rawKind)
        else {
            return nil
        }

        switch kind {
        case .appContainer:
            return try appContainerURL()
        case .iCloudContainer:
            return try saveICloudContainerLocation(defaults: defaults)
        case .externalFolder:
            guard let bookmark = defaults.data(forKey: DefaultsKey.bookmark) else {
                return nil
            }
            var isStale = false
            let url = try URL(
                resolvingBookmarkData: bookmark,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
            if isStale {
                _ = try saveExternalLocation(url, defaults: defaults)
            }
            return url
        }
    }

    static func clearSavedLocation(defaults: UserDefaults = .standard) {
        defaults.removeObject(forKey: DefaultsKey.storageKind)
        defaults.removeObject(forKey: DefaultsKey.bookmark)
    }

    static func withAccess<T>(to folderURL: URL, _ operation: (URL) throws -> T) throws -> T {
        let didAccess = folderURL.startAccessingSecurityScopedResource()
        defer {
            if didAccess {
                folderURL.stopAccessingSecurityScopedResource()
            }
        }
        return try operation(folderURL)
    }
}
