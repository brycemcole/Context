import UIKit
import UniformTypeIdentifiers
import LinkPresentation

final class ShareViewController: UIViewController, UITableViewDataSource, UITableViewDelegate {
    private struct DestinationRow {
        let destination: VaultShareDestination?
        let depth: Int
    }

    private var destinationRows: [DestinationRow] = []
    private var allDestinations: [VaultShareDestination] = []
    private var selectedDestinationID: UUID?
    private var revealsHiddenDestinations = false
    private var isSaving = false
    private let tableView = UITableView(frame: .zero, style: .insetGrouped)
    private let addButton = UIButton(type: .system)

    private var isInstantAction: Bool {
        Bundle.main.object(forInfoDictionaryKey: "ContextShareMode") as? String == "instant"
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        VaultPrivacyLog.installCrashHandlers()
        VaultPrivacyLog.event("share extension opened", category: "lifecycle")
        if isInstantAction {
            view.backgroundColor = .clear
            view.isUserInteractionEnabled = false
            preferredContentSize = CGSize(width: 1, height: 1)
            Task { await intakeAndComplete() }
        } else {
            configureDestinationPicker()
        }
    }

    private func configureDestinationPicker() {
        view.backgroundColor = .systemGroupedBackground
        preferredContentSize = CGSize(width: 420, height: 560)
        allDestinations = (try? VaultShareDestinationStore.load().destinations) ?? []
        rebuildDestinationRows()

        let header = UIView()
        header.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(header)

        var cancelConfiguration = UIButton.Configuration.plain()
        cancelConfiguration.title = "Cancel"
        let cancelButton = UIButton(configuration: cancelConfiguration)
        cancelButton.addTarget(self, action: #selector(cancelShare), for: .touchUpInside)
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(cancelButton)

        let titleLabel = UILabel()
        titleLabel.text = "Add to Context"
        titleLabel.font = .preferredFont(forTextStyle: .headline)
        titleLabel.adjustsFontForContentSizeCategory = true
        titleLabel.textAlignment = .center
        titleLabel.isUserInteractionEnabled = true
        titleLabel.accessibilityHint = "Triple-tap to reveal hidden folders"
        let hiddenGesture = UITapGestureRecognizer(target: self, action: #selector(revealHiddenDestinations))
        hiddenGesture.numberOfTapsRequired = 3
        titleLabel.addGestureRecognizer(hiddenGesture)
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(titleLabel)

        var addConfiguration = UIButton.Configuration.plain()
        addConfiguration.title = "Add"
        addConfiguration.baseForegroundColor = view.tintColor
        addButton.configuration = addConfiguration
        addButton.titleLabel?.font = .preferredFont(forTextStyle: .headline)
        addButton.addTarget(self, action: #selector(addShare), for: .touchUpInside)
        addButton.translatesAutoresizingMaskIntoConstraints = false
        header.addSubview(addButton)

        tableView.dataSource = self
        tableView.delegate = self
        tableView.backgroundColor = .clear
        tableView.register(UITableViewCell.self, forCellReuseIdentifier: "Destination")
        tableView.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(tableView)

        NSLayoutConstraint.activate([
            header.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            header.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            header.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            header.heightAnchor.constraint(equalToConstant: 56),
            cancelButton.leadingAnchor.constraint(equalTo: header.leadingAnchor, constant: 10),
            cancelButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            addButton.trailingAnchor.constraint(equalTo: header.trailingAnchor, constant: -10),
            addButton.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            titleLabel.leadingAnchor.constraint(greaterThanOrEqualTo: cancelButton.trailingAnchor, constant: 8),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: addButton.leadingAnchor, constant: -8),
            titleLabel.centerXAnchor.constraint(equalTo: header.centerXAnchor),
            titleLabel.centerYAnchor.constraint(equalTo: header.centerYAnchor),
            tableView.topAnchor.constraint(equalTo: header.bottomAnchor),
            tableView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            tableView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            tableView.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        ])
    }

    private func rebuildDestinationRows() {
        let visible = allDestinations.filter { revealsHiddenDestinations || !$0.isHidden }
        let byID = Dictionary(uniqueKeysWithValues: allDestinations.map { ($0.id, $0) })
        func depth(of destination: VaultShareDestination) -> Int {
            var result = 0
            var parentID = destination.parentID
            var visited = Set<UUID>()
            while let id = parentID, visited.insert(id).inserted, let parent = byID[id] {
                result += 1
                parentID = parent.parentID
            }
            return result
        }
        func path(of destination: VaultShareDestination) -> String {
            var names = [destination.name]
            var parentID = destination.parentID
            var visited = Set<UUID>()
            while let id = parentID, visited.insert(id).inserted, let parent = byID[id] {
                names.append(parent.name)
                parentID = parent.parentID
            }
            return names.reversed().joined(separator: "\u{0}")
        }
        let sorted = visible.sorted { lhs, rhs in
            if lhs.sortIndex != rhs.sortIndex,
               lhs.parentID == rhs.parentID,
               let left = lhs.sortIndex,
               let right = rhs.sortIndex {
                return left < right
            }
            return path(of: lhs).localizedStandardCompare(path(of: rhs)) == .orderedAscending
        }
        destinationRows = [DestinationRow(destination: nil, depth: 0)]
            + sorted.map { DestinationRow(destination: $0, depth: depth(of: $0)) }
        tableView.reloadData()
    }

    @objc private func cancelShare() {
        extensionContext?.cancelRequest(withError: CocoaError(.userCancelled))
    }

    @objc private func addShare() {
        guard !isSaving else { return }
        isSaving = true
        addButton.isEnabled = false
        addButton.configuration?.showsActivityIndicator = true
        tableView.isUserInteractionEnabled = false
        Task { await intakeAndComplete() }
    }

    @objc private func revealHiddenDestinations() {
        guard !revealsHiddenDestinations, allDestinations.contains(where: \.isHidden) else { return }
        Task {
            guard await VaultShareDestinationStore.authenticateHiddenDestinations() else { return }
            revealsHiddenDestinations = true
            rebuildDestinationRows()
        }
    }

    func numberOfSections(in tableView: UITableView) -> Int { 1 }

    func tableView(_ tableView: UITableView, numberOfRowsInSection section: Int) -> Int {
        destinationRows.count
    }

    func tableView(_ tableView: UITableView, titleForHeaderInSection section: Int) -> String? {
        "Destination"
    }

    func tableView(_ tableView: UITableView, cellForRowAt indexPath: IndexPath) -> UITableViewCell {
        let row = destinationRows[indexPath.row]
        let cell = tableView.dequeueReusableCell(withIdentifier: "Destination", for: indexPath)
        var configuration = cell.defaultContentConfiguration()
        configuration.text = row.destination?.name ?? "Input"
        configuration.secondaryText = row.destination == nil ? "Default" : nil
        configuration.image = UIImage(systemName: row.destination?.iconName ?? "tray.full.fill")
        configuration.directionalLayoutMargins.leading = CGFloat(row.depth) * 20
        cell.contentConfiguration = configuration
        cell.accessoryType = row.destination?.id == selectedDestinationID
            || (row.destination == nil && selectedDestinationID == nil) ? .checkmark : .none
        return cell
    }

    func tableView(_ tableView: UITableView, didSelectRowAt indexPath: IndexPath) {
        selectedDestinationID = destinationRows[indexPath.row].destination?.id
        tableView.reloadData()
        tableView.deselectRow(at: indexPath, animated: true)
    }

    private func intakeAndComplete() async {
        let destinationFolderID = selectedDestinationID
        let extensionItems = extensionContext?.inputItems
            .compactMap { $0 as? NSExtensionItem } ?? []
        let providers = extensionItems.flatMap { $0.attachments ?? [] }
        defer { extensionContext?.completeRequest(returningItems: nil) }

        let sharedWebURL = await loadSharedWebURL(from: extensionItems, providers: providers)

        // Social apps may advertise one or more preview attachments with the
        // canonical post URL. Keep the URL as the single source of truth so the
        // main app can archive the author, full text, and every media item together.
        if let sharedWebURL, ShareAttachmentPolicy.isArchivablePostURL(sharedWebURL) {
            do {
                try await persist {
                    try VaultShareInbox.save(
                        data: Data(sharedWebURL.absoluteString.utf8),
                        originalName: sharedWebURL.host ?? "X Post",
                        contentTypeIdentifier: UTType.url.identifier,
                        sourceURL: sharedWebURL.absoluteString,
                        destinationFolderID: destinationFolderID
                    )
                }
            } catch {
                VaultPrivacyLog.failure("share post URL intake failed", error: error, category: "share-extension")
            }
            return
        }

        let preferMedia = ShareAttachmentPolicy.shouldPreferMedia(
            for: providers.map(\.registeredTypeIdentifiers)
        )
        var provenanceURL: URL?
        if preferMedia, let sharedWebURL {
            // Preserve the originating post URL alongside every advertised
            // media attachment so Input can later organize it by source.
            provenanceURL = sharedWebURL
        }

        // A Photos share can also advertise a URL representation. When the share
        // contains multiple media providers, every attachment wins over that URL.
        if preferMedia {
            for provider in providers {
                guard let typeIdentifier = ShareAttachmentPolicy.preferredMediaTypeIdentifier(
                    in: provider.registeredTypeIdentifiers
                ) else { continue }
                var saved = false
                do {
                    saved = try await saveFileBacked(
                        provider,
                        typeIdentifier: typeIdentifier,
                        provenanceURL: provenanceURL
                    )
                } catch {
                    VaultPrivacyLog.failure("share file-backed intake failed", error: error, category: "share-extension")
                }
                if !saved {
                    do {
                        try await save(provider, provenanceURL: provenanceURL)
                    } catch {
                        VaultPrivacyLog.failure("share attachment intake failed", error: error, category: "share-extension")
                    }
                }
            }
            return
        }

        // A single web share should remain a link even when it advertises a preview image.
        if let url = sharedWebURL {
            do {
                try await persist {
                    try VaultShareInbox.save(
                        data: Data(url.absoluteString.utf8),
                        originalName: url.host ?? "Saved Link",
                        contentTypeIdentifier: UTType.url.identifier,
                        sourceURL: url.absoluteString,
                        destinationFolderID: destinationFolderID
                    )
                }
            } catch {
                VaultPrivacyLog.failure("share link intake failed", error: error, category: "share-extension")
            }
            return
        }

        for provider in providers {
            do {
                try await save(provider)
            } catch {
                VaultPrivacyLog.failure("share attachment intake failed", error: error, category: "share-extension")
                // A single unsupported attachment should not strand the extension UI.
                continue
            }
        }
    }

    private func save(_ provider: NSItemProvider, provenanceURL: URL? = nil) async throws {
        let destinationFolderID = selectedDestinationID
        let typeIdentifier = preferredType(for: provider)
        if typeIdentifier != UTType.url.identifier,
           typeIdentifier != UTType.plainText.identifier,
           (try? await saveFileBacked(
               provider,
               typeIdentifier: typeIdentifier,
               provenanceURL: provenanceURL
           )) == true {
            return
        }

        if provider.canLoadObject(ofClass: UIImage.self),
           let image = try await loadImage(from: provider) {
            let hasAlpha = image.cgImage.map {
                [.first, .last, .premultipliedFirst, .premultipliedLast].contains($0.alphaInfo)
            } ?? false
            let data = hasAlpha ? image.pngData() : image.jpegData(compressionQuality: 0.95)
            guard let data else { throw CocoaError(.fileReadCorruptFile) }
            let type: UTType = hasAlpha ? .png : .jpeg
            let baseName = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
            var name = (baseName?.isEmpty == false ? baseName! : "Shared-Image-\(UUID().uuidString.prefix(8))")
            if URL(fileURLWithPath: name).pathExtension.isEmpty {
                name += ".\(type.preferredFilenameExtension ?? "jpg")"
            }
            let savedName = name
            let savedTypeIdentifier = type.identifier
            let savedSourceURL = provenanceURL?.absoluteString
            try await persist {
                try VaultShareInbox.save(
                    data: data,
                    originalName: savedName,
                    contentTypeIdentifier: savedTypeIdentifier,
                    sourceURL: savedSourceURL,
                    destinationFolderID: destinationFolderID
                )
            }
            return
        }

        if typeIdentifier == UTType.url.identifier,
           let url = try await loadURL(from: provider, typeIdentifier: typeIdentifier) {
            try await persist {
                try VaultShareInbox.save(
                    data: Data(url.absoluteString.utf8),
                    originalName: url.host.map { "Queued-\($0).url" } ?? "Queued-Link.url",
                    contentTypeIdentifier: UTType.url.identifier,
                    sourceURL: url.absoluteString,
                    destinationFolderID: destinationFolderID
                )
            }
            return
        }

        let data = try await loadData(from: provider, typeIdentifier: typeIdentifier)
        let declaredType = UTType(typeIdentifier) ?? .data
        var type = SharedContentSniffer.infer(data: data, declaredType: declaredType, suggestedName: provider.suggestedName)
        var finalData = data
        if let unwrapped = SharedContentSniffer.unwrapArchivedMedia(data) {
            type = unwrapped.type
            finalData = unwrapped.data
        } else if type == .data,
                  let image = try? NSKeyedUnarchiver.unarchivedObject(ofClass: UIImage.self, from: data),
                  let imageData = image.jpegData(compressionQuality: 0.95) {
            type = .jpeg
            finalData = imageData
        }
        if type.conforms(to: .url), let url = SharedContentSniffer.textURL(in: finalData) {
            try await persist {
                try VaultShareInbox.save(
                    data: Data(url.absoluteString.utf8),
                    originalName: url.host.map { "Queued-\($0).url" } ?? "Queued-Link.url",
                    contentTypeIdentifier: UTType.url.identifier,
                    sourceURL: url.absoluteString,
                    destinationFolderID: destinationFolderID
                )
            }
            return
        }
        let ext = type.preferredFilenameExtension ?? "data"
        let suggested = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
        var name = (suggested?.isEmpty == false ? suggested! : "Shared-\(UUID().uuidString.prefix(8))")
        if URL(fileURLWithPath: name).pathExtension.isEmpty { name += ".\(ext)" }
        let savedData = finalData
        let savedName = name
        let savedTypeIdentifier = type.identifier
        let savedSourceURL = provenanceURL?.absoluteString
        try await persist {
            try VaultShareInbox.save(
                data: savedData,
                originalName: savedName,
                contentTypeIdentifier: savedTypeIdentifier,
                sourceURL: savedSourceURL,
                destinationFolderID: destinationFolderID
            )
        }
    }

    private func saveFileBacked(
        _ provider: NSItemProvider,
        typeIdentifier: String,
        provenanceURL: URL? = nil
    ) async throws -> Bool {
        let declaredType = UTType(typeIdentifier) ?? .data
        var name = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        if name.isEmpty { name = "Shared-\(UUID().uuidString.prefix(8))" }
        if URL(fileURLWithPath: name).pathExtension.isEmpty,
           let ext = declaredType.preferredFilenameExtension {
            name += ".\(ext)"
        }
        let finalName = name
        let destinationFolderID = selectedDestinationID
        return try await withCheckedThrowingContinuation { continuation in
            provider.loadFileRepresentation(forTypeIdentifier: typeIdentifier) { url, error in
                if let error {
                    continuation.resume(throwing: error)
                    return
                }
                guard let url else {
                    continuation.resume(returning: false)
                    return
                }
                Task.detached(priority: .utility) {
                    do {
                        try VaultShareInbox.save(
                            fileAt: url,
                            originalName: finalName,
                            contentTypeIdentifier: declaredType.identifier,
                            provenanceURL: provenanceURL?.absoluteString,
                            destinationFolderID: destinationFolderID
                        )
                        continuation.resume(returning: true)
                    } catch {
                        continuation.resume(throwing: error)
                    }
                }
            }
        }
    }

    private func persist(_ operation: @escaping @Sendable () throws -> Void) async throws {
        try await Task.detached(priority: .utility, operation: operation).value
    }

    private func loadImage(from provider: NSItemProvider) async throws -> UIImage? {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadObject(ofClass: UIImage.self) { object, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: object as? UIImage) }
            }
        }
    }


    private func loadURL(from provider: NSItemProvider, typeIdentifier: String) async throws -> URL? {
        ShareAttachmentPolicy.preferredWebURL(
            from: try await loadURLs(from: provider, typeIdentifier: typeIdentifier)
        )
    }

    private func loadURLs(from provider: NSItemProvider, typeIdentifier: String) async throws -> [URL] {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadItem(forTypeIdentifier: typeIdentifier) { item, error in
                if let error { continuation.resume(throwing: error) }
                else { continuation.resume(returning: Self.webURLs(in: item)) }
            }
        }
    }

    private func loadSharedWebURL(
        from extensionItems: [NSExtensionItem],
        providers: [NSItemProvider]
    ) async -> URL? {
        var metadataCandidates: [URL] = []
        var directCandidates: [URL] = []
        for item in extensionItems {
            metadataCandidates.append(contentsOf: Self.webURLs(in: item.attributedContentText))
            metadataCandidates.append(contentsOf: Self.webURLs(in: item.userInfo))
        }

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.url.identifier) {
            directCandidates.append(contentsOf: (try? await loadURLs(
                from: provider,
                typeIdentifier: UTType.url.identifier
            )) ?? [])
        }

        // Reddit's iOS app can vend the post URL as NSString/plain text beside
        // its JPEG preview. Recover that URL before attachment selection so the
        // complete post is archived instead of importing only the preview image.
        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.plainText.identifier) {
            directCandidates.append(contentsOf: (try? await loadURLs(
                from: provider,
                typeIdentifier: UTType.plainText.identifier
            )) ?? [])
        }

        // Some share clients wrap the canonical URL in HTML, RTF, or a property
        // list. Inspect only lightweight non-media representations before falling
        // back to the advertised JPEG/movie attachments.
        for provider in providers {
            for identifier in provider.registeredTypeIdentifiers {
                guard let type = UTType(identifier),
                      !type.conforms(to: .image),
                      !type.conforms(to: .movie),
                      !type.conforms(to: .video)
                else { continue }
                let lowerIdentifier = identifier.lowercased()
                let mayContainLink = type.conforms(to: .text) || type.conforms(to: .url)
                    || type.conforms(to: .propertyList) || type.conforms(to: .html)
                    || lowerIdentifier.contains("link") || lowerIdentifier.contains("metadata")
                    || lowerIdentifier.contains("reddit") || lowerIdentifier.contains("instagram")
                    || lowerIdentifier.contains("twitter") || lowerIdentifier.contains("tumblr")
                guard mayContainLink else { continue }
                metadataCandidates.append(contentsOf: (try? await loadURLs(
                    from: provider,
                    typeIdentifier: identifier
                )) ?? [])
            }
        }
        let sourceHint = providers.flatMap { provider in
            [provider.suggestedName].compactMap { $0 } + provider.registeredTypeIdentifiers
        }.joined(separator: " ")
        return ShareAttachmentPolicy.preferredSharedPostURL(
            directURLs: directCandidates,
            metadataURLs: metadataCandidates,
            sourceHint: sourceHint
        )
    }

    nonisolated private static func webURLs(in value: Any?) -> [URL] {
        if let metadata = value as? LPLinkMetadata {
            return uniqueURLs([metadata.originalURL, metadata.url].compactMap { $0 })
        }
        if let url = value as? URL,
           let scheme = url.scheme?.lowercased(), ["http", "https"].contains(scheme) {
            return [url]
        }
        if let text = value as? String { return ShareAttachmentPolicy.webURLs(in: text) }
        if let text = value as? NSString { return ShareAttachmentPolicy.webURLs(in: text as String) }
        if let attributed = value as? NSAttributedString {
            var urls = ShareAttachmentPolicy.webURLs(in: attributed.string)
            attributed.enumerateAttributes(
                in: NSRange(location: 0, length: attributed.length),
                options: []
            ) { attributes, _, _ in
                for nested in attributes.values {
                    urls.append(contentsOf: webURLs(in: nested))
                }
            }
            return uniqueURLs(urls)
        }
        if let data = value as? Data {
            var urls: [URL] = []
            if let metadata = try? NSKeyedUnarchiver.unarchivedObject(
                ofClass: LPLinkMetadata.self,
                from: data
            ) {
                urls.append(contentsOf: webURLs(in: metadata))
            }
            if let propertyList = try? PropertyListSerialization.propertyList(from: data, options: [], format: nil) {
                urls.append(contentsOf: webURLs(in: propertyList))
            }
            if let json = try? JSONSerialization.jsonObject(with: data) {
                urls.append(contentsOf: webURLs(in: json))
            }
            if let text = String(data: data, encoding: .utf8) {
                urls.append(contentsOf: ShareAttachmentPolicy.webURLs(in: text))
            }
            return uniqueURLs(urls)
        }
        if let dictionary = value as? [AnyHashable: Any] {
            var urls: [URL] = []
            for (key, nested) in dictionary {
                urls.append(contentsOf: webURLs(in: key))
                urls.append(contentsOf: webURLs(in: nested))
            }
            return uniqueURLs(urls)
        }
        if let array = value as? [Any] {
            var urls: [URL] = []
            for nested in array {
                urls.append(contentsOf: webURLs(in: nested))
            }
            return uniqueURLs(urls)
        }
        if let set = value as? NSSet {
            return uniqueURLs(set.allObjects.flatMap { webURLs(in: $0) })
        }
        return []
    }

    nonisolated private static func uniqueURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.absoluteString).inserted }
    }

    private func loadData(from provider: NSItemProvider, typeIdentifier: String) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: typeIdentifier) { data, error in
                if let error { continuation.resume(throwing: error) }
                else if let data { continuation.resume(returning: data) }
                else { continuation.resume(throwing: CocoaError(.fileReadUnknown)) }
            }
        }
    }

    private func preferredType(for provider: NSItemProvider) -> String {
        ShareAttachmentPolicy.preferredTypeIdentifier(in: provider.registeredTypeIdentifiers)
    }
}
