import UIKit
import UniformTypeIdentifiers
import LinkPresentation

final class ShareViewController: UIViewController {
    override func viewDidLoad() {
        super.viewDidLoad()
        VaultPrivacyLog.installCrashHandlers()
        VaultPrivacyLog.event("share extension opened", category: "lifecycle")
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        preferredContentSize = CGSize(width: 1, height: 1)
        Task { await intakeAndComplete() }
    }

    private func intakeAndComplete() async {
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
                        sourceURL: sharedWebURL.absoluteString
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
                        sourceURL: url.absoluteString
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
                    sourceURL: savedSourceURL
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
                    sourceURL: url.absoluteString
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
                    sourceURL: url.absoluteString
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
                sourceURL: savedSourceURL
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
                            provenanceURL: provenanceURL?.absoluteString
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
