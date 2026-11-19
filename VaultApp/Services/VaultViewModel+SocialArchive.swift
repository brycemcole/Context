import CryptoKit
import AVFoundation
import BackgroundTasks
import Foundation
import LinkPresentation
import OSLog
import os
import QuickLookThumbnailing
import UIKit
import UniformTypeIdentifiers
import ZIPFoundation

/// Social post archiving: Instagram, Tumblr, X, TikTok and Threads links saved as
/// self-contained post archives, plus the legacy-link migration sweep.
@MainActor
extension VaultViewModel {
    @discardableResult
    func replaceArchive(_ entry: VaultEntry, with media: [LoadedSocialPostArchive.Media], sourceApplication: String? = nil, sourceURL: String? = nil) async -> Bool {
        guard await saveArchiveMedia(media, sourceApplication: sourceApplication, sourceURL: sourceURL, destinationFolderID: entry.folderID) else { return false }
        moveToTrash(entryIDs: [entry.id])
        statusMessage = "Saved media to the folder and replaced the post."
        return true
    }

    @discardableResult
    func saveArchiveMedia(_ media: [LoadedSocialPostArchive.Media], sourceApplication: String? = nil, sourceURL: String? = nil, destinationFolderID: UUID?) async -> Bool {
        guard !media.isEmpty else { return false }
        var payloads: [ImportPayload] = []
        for item in media {
            guard let url = try? await item.preparedFileURL(),
                  let data = await Task.detached(priority: .userInitiated, operation: {
                      try? Data(contentsOf: url)
                  }).value else { continue }
            let contentType = UTType(item.metadata.contentTypeIdentifier) ?? (item.metadata.kind == .photo ? .jpeg : .mpeg4Movie)
            let ext = contentType.preferredFilenameExtension ?? (item.metadata.kind == .photo ? "jpg" : "mp4")
            payloads.append(ImportPayload(
                data: data,
                originalName: "post-\(item.id + 1).\(ext)",
                contentType: contentType,
                kind: VaultStore.kind(for: contentType),
                capturedAt: Date(),
                sourceURL: item.metadata.sourceURL,
                sourceApplication: sourceApplication ?? sourceURL
            ))
        }
        guard !payloads.isEmpty else {
            recordImportFailure("No media could be read from this archive.")
            return false
        }
        let ok = await importPayloads(payloads, destinationFolderID: destinationFolderID)
        statusMessage = ok ? "Saved \(payloads.count) item\(payloads.count == 1 ? "" : "s") from the archive." : statusMessage
        return ok
    }

    /// Returns true for every archive-capable social post URL so legacy links
    /// never fall through to generic LinkPresentation/thumbnail enrichment.
    /// A network failure leaves the original link intact and schedules a later
    /// retry.
    func isArchivableSocialLink(_ url: URL) -> Bool {
        socialArchiveProvider(for: url) != nil
    }

    func archiveLinkOnDemand(_ entry: VaultEntry) async -> VaultEntry? {
        guard entry.kind == .link else { return nil }
        await retrySocialPostArchive(entry)
        return manifest.entries.first(where: { $0.id == entry.id })
    }

    func retrySocialPostArchive(_ entry: VaultEntry) async {
        _ = await retrySocialPostArchiveReportingOutcome(entry)
    }

    enum SocialPostArchiveRetryOutcome: Equatable {
        case archived
        case failed(String)
        case alreadyRunning
        case cancelled
    }

    func retrySocialPostArchiveReportingOutcome(_ entry: VaultEntry) async -> SocialPostArchiveRetryOutcome {
        guard let folderURL, let key else { return .failed("Unlock the vault before retrying this post.") }

        // Claim the entry before reading its stored source: source resolution
        // suspends, and a second retry must not reset state around the pass
        // that already owns this link.
        guard linkMetadataFetches.insert(entry.id).inserted else { return .alreadyRunning }
        defer { linkMetadataFetches.remove(entry.id) }

        // A saved copy can carry a login or consent URL where the share link
        // belongs, so accept any candidate a social provider recognises.
        let candidates = await storedLinkCandidates(for: entry)
        guard let sourceURL = preferredSocialArchiveSource(in: candidates),
              let provider = socialArchiveProvider(for: sourceURL) else {
            let failedID = entryTransferState.log(
                "Retrying archive",
                detail: entry.originalName,
                currentItemName: entry.originalName,
                systemImage: "arrow.clockwise",
                key: Self.linkWorkOperationKey(entry.id)
            )
            entryTransferState.fail(
                failedID,
                error: VaultImportFailure(message: "This item doesn’t point at a post Context can archive.")
            )
            return .failed("This item doesn’t point at a post Context can archive.")
        }

        let operationID = entryTransferState.log(
            "Retrying \(provider) archive",
            detail: Self.linkPathDescriptor(for: sourceURL) ?? sourceURL.absoluteString,
            currentItemName: Self.operationDisplayName(for: entry, sourceURL: sourceURL),
            previewURL: sourceURL,
            systemImage: "arrow.clockwise",
            key: Self.linkWorkOperationKey(entry.id)
        )

        entryTransferState.clearSuppression(key: Self.socialLinkSweepOperationKey)
        entryTransferState.clearSuppression(key: Self.linkWorkOperationKey(entry.id))
        clearLinkRetry(for: entry.id)

        guard entry.kind == .link || entry.isSocialPostArchive || entry.isArchivableSocialPost else {
            entryTransferState.fail(
                operationID,
                error: VaultImportFailure(message: "This item is stored as a file, so it can’t be replaced with a post archive.")
            )
            return .failed("This item is stored as a file, so it can’t be replaced with a post archive.")
        }

        let requiresVideo: Bool
        if provider == "Instagram" {
            requiresVideo = await archivedPostContainsVideo(entry)
        } else {
            requiresVideo = false
        }
        guard var payload = await resolveGatedSharedMedia(from: sourceURL, requiresInstagramVideo: requiresVideo) else {
            let error = await socialArchiveFailure(provider: provider, url: sourceURL)
            entryTransferState.fail(
                operationID,
                error: error
            )
            return .failed(error.localizedDescription)
        }
        payload.capturedAt = payload.capturedAt ?? entry.capturedAt
        payload.sourceApplication = payload.sourceApplication ?? entry.sourceApplication
        let replacementPayload = payload

        await importGate.acquire(priority: .userInitiated)
        defer { Task { await importGate.release() } }
        guard !Task.isCancelled else { return .cancelled }
        // Deleting the entry mid-flight is the one case that stays quiet.
        guard manifest.entries.contains(where: { $0.id == entry.id }) else { return .cancelled }

        let currentManifest = manifest
        manifestGeneration += 1
        let generation = manifestGeneration
        do {
            guard let replaced = try await manifestWriter.perform(generation: generation, {
                try VaultStore.replaceEntryWithPayload(
                    entry,
                    with: replacementPayload,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: currentManifest
                )
            }) else { return .cancelled }
            manifest = replaced
            thumbnailCache.removeValue(forKey: entry.id)
            previewCache.removeValue(forKey: entry.id)
            entryTransferState.complete(
                operationID,
                label: entry.kind == .link ? "Archived: \(Self.operationDisplayName(for: entry, sourceURL: sourceURL))" : "Archive refreshed",
                detail: "Replaced with newly downloaded \(provider) content"
            )
            syncStatus = localSaveStatus(entry.kind == .link ? "Archived \(provider) post" : "Refreshed \(provider) archive")
            scheduleICloudUploadMonitoring()
            return .archived
        } catch {
            entryTransferState.fail(operationID, error: error)
            return .failed(error.localizedDescription)
        }
    }

    private func archivedPostContainsVideo(_ entry: VaultEntry) async -> Bool {
        if let rawSourceURL = entry.sourceURL,
           let sourceURL = URL(string: rawSourceURL),
           InstagramMediaService.isVideoPostURL(sourceURL) {
            return true
        }
        if let storedURL = await storedLinkURL(for: entry),
           InstagramMediaService.isVideoPostURL(storedURL) {
            return true
        }
        guard let archiveURL = await previewURL(for: entry),
              let archive = try? SocialPostArchiveService.loadArchive(at: archiveURL) else { return false }
        defer { archive.removeExtractedFiles() }
        if archive.document.media.contains(where: { $0.kind == .video }) {
            return true
        }
        return URL(string: archive.document.sourceURL).map(InstagramMediaService.isVideoPostURL) == true
    }

    /// What the archive pass did with a saved link. The enrichment pass needs
    /// to tell "the entry is now a post archive" apart from "the post could not
    /// be fetched", so a failed archive can still fill the link card instead of
    /// leaving it blank.
    enum SocialLinkMigrationOutcome {
        case archived
        case unavailable
        case deferred
        case notApplicable
    }

    @discardableResult
    func migrateLegacySocialLinkIfNeeded(for entry: VaultEntry, sourceURL: URL, claimedByCaller: Bool = false) async -> SocialLinkMigrationOutcome {
        guard entry.kind == .link,
              !entryIsInHiddenFolder(entry) || allowsHiddenLinkPreviewFetch,
              let provider = socialArchiveProvider(for: sourceURL) else { return .notApplicable }
        // Both entry points into archiving are automatic — the launch sweep and
        // the library view's per-cell enrichment. Pausing archiving has to stop
        // both, or scrolling silently restarts everything the user cancelled.
        guard !entryTransferState.isSuppressed(key: Self.socialLinkSweepOperationKey),
              !entryTransferState.isSuppressed(key: Self.linkWorkOperationKey(entry.id)) else { return .deferred }
        if !claimedByCaller {
            guard linkMetadataFetches.insert(entry.id).inserted else { return .deferred }
        }
        defer { if !claimedByCaller { linkMetadataFetches.remove(entry.id) } }
        guard let folderURL, let key else { return .deferred }
        if let retryAfter = linkMetadataRetryAfter[entry.id], retryAfter > Date() { return .deferred }

        let operationID = entryTransferState.log(
            "Archiving \(provider) post",
            detail: Self.linkPathDescriptor(for: sourceURL) ?? sourceURL.absoluteString,
            currentItemName: Self.operationDisplayName(for: entry, sourceURL: sourceURL),
            previewURL: sourceURL,
            systemImage: "archivebox.fill",
            key: Self.linkWorkOperationKey(entry.id),
            cancellation: { [weak self] in
                self?.socialLinkMigrationTask?.cancel()
                self?.linkMetadataTasks[entry.id]?.cancel()
            }
        )
        guard !Task.isCancelled,
              !entryTransferState.isCancellationRequested(operationID) else { return .deferred }
        entryTransferState.update(
            operationID,
            detail: "Archiving the full \(provider) post",
            currentItemName: Self.operationDisplayName(for: entry, sourceURL: sourceURL),
            previewURL: sourceURL
        )
        guard var fetchedPayload = await resolveGatedSharedMedia(from: sourceURL) else {
            scheduleLinkRetry(for: entry.id, after: provider == "X" ? 15 * 60 : 10 * 60)
            entryTransferState.fail(
                operationID,
                error: await socialArchiveFailure(provider: provider, url: sourceURL)
            )
            return .unavailable
        }
        guard !entryTransferState.isCancellationRequested(operationID) else { return .deferred }
        fetchedPayload.capturedAt = fetchedPayload.capturedAt ?? entry.capturedAt
        fetchedPayload.sourceApplication = fetchedPayload.sourceApplication ?? entry.sourceApplication
        let payload = fetchedPayload

        await importGate.acquire(priority: .background)
        defer { Task { await importGate.release() } }
        guard !Task.isCancelled else {
            entryTransferState.complete(operationID, label: "Archive deferred", detail: "The link remains saved")
            return .deferred
        }
        guard manifest.entries.contains(where: { $0.id == entry.id && $0.kind == .link }) else {
            entryTransferState.complete(operationID, label: "Archive skipped", detail: "The saved link changed")
            return .deferred
        }

        let currentManifest = manifest
        manifestGeneration += 1
        let generation = manifestGeneration
        do {
            guard let migrated = try await manifestWriter.perform(generation: generation, {
                try VaultStore.replaceEntryWithPayload(
                    entry,
                    with: payload,
                    folderURL: folderURL,
                    key: key,
                    currentManifest: currentManifest
                )
            }) else {
                entryTransferState.complete(operationID, label: "Archive deferred", detail: "The link remains saved")
                return .deferred
            }
            manifest = migrated
            if let updated = migrated.entries.first(where: { $0.id == entry.id }) {
                entriesByID[entry.id] = updated
                if let folderID = updated.folderID, var entries = activeEntriesByFolderID[folderID],
                   let index = entries.firstIndex(where: { $0.id == entry.id }) {
                    entries[index] = updated
                    activeEntriesByFolderID[folderID] = entries
                }
            }
            clearLinkRetry(for: entry.id)
            thumbnailCache.removeValue(forKey: entry.id)
            previewCache.removeValue(forKey: entry.id)
            entryTransferState.complete(
                operationID,
                label: "Archived: \(Self.operationDisplayName(for: entry, sourceURL: sourceURL))",
                detail: "Saved as a \(provider) post"
            )
            syncStatus = localSaveStatus("Archived \(provider) post")
            scheduleICloudUploadMonitoring()
            return .archived
        } catch {
            scheduleLinkRetry(for: entry.id, after: provider == "X" ? 15 * 60 : 10 * 60)
            entryTransferState.fail(operationID, error: error)
            return .unavailable
        }
    }

    /// Converts every existing eligible social link into a full archive.
    /// The work is deliberately sequential: each archive can download
    /// multiple media objects, and a single serialized pass avoids a
    /// download burst while still processing the whole library.
    ///
    /// This is triggered manually from Settings rather than running
    /// automatically on unlock.
    func archiveSocialLinks() async {
        guard socialLinkMigrationTask == nil else { return }
        entryTransferState.clearSuppression(key: Self.socialLinkSweepOperationKey)
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSocialLinkArchiveSweep()
        }
        socialLinkMigrationTask = task
        await task.value
        socialLinkMigrationTask = nil
    }

    var isSocialLinkArchiveRunning: Bool {
        socialLinkMigrationTask != nil
    }

    private func performSocialLinkArchiveSweep() async {
        let candidates = manifest.entries.filter { $0.deletedAt == nil && $0.kind == .link }
        guard !candidates.isEmpty else { return }
        guard !entryTransferState.isSuppressed(key: Self.socialLinkSweepOperationKey) else { return }

        let operationID = entryTransferState.log(
            "Checking saved links",
            detail: "Looking for social posts among \(candidates.count) link\(candidates.count == 1 ? "" : "s")",
            progress: 0,
            currentItemName: candidates.first?.originalName,
            systemImage: "link",
            key: Self.socialLinkSweepOperationKey,
            cancellation: { [weak self] in self?.socialLinkMigrationTask?.cancel() }
        )
        var eligibleCount = 0
        var migratedCount = 0

        for (index, entry) in candidates.enumerated() {
            guard !Task.isCancelled, !entryTransferState.isCancellationRequested(operationID) else { return }
            let sourceURL = await storedLinkURL(for: entry)
            entryTransferState.update(
                operationID,
                detail: "Checking link \(index + 1) of \(candidates.count)",
                progress: Double(index) / Double(candidates.count),
                currentItemName: Self.operationDisplayName(for: entry, sourceURL: sourceURL),
                previewURL: sourceURL
            )
            guard manifest.entries.contains(where: { $0.id == entry.id && $0.kind == .link }) else { continue }
            guard let sourceURL,
                  socialArchiveProvider(for: sourceURL) != nil else { continue }
            eligibleCount += 1
            _ = await migrateLegacySocialLinkIfNeeded(for: entry, sourceURL: sourceURL)
            if manifest.entries.first(where: { $0.id == entry.id })?.kind != .link {
                migratedCount += 1
            }
        }

        entryTransferState.complete(
            operationID,
            label: "Saved link check complete",
            detail: eligibleCount == 0
                ? "No social posts found"
                : migratedCount == 0
                ? "No social links could be archived yet"
                : "Archived \(migratedCount) of \(eligibleCount) social link\(eligibleCount == 1 ? "" : "s")"
        )
    }

    private func storedLinkCandidates(for entry: VaultEntry) async -> [URL] {
        var candidates: [URL] = []
        func append(_ url: URL?) {
            guard let url,
                  ["http", "https"].contains(url.scheme?.lowercased() ?? ""),
                  !candidates.contains(url) else { return }
            candidates.append(url)
        }
        if let sourceURL = entry.sourceURL,
           let url = URL(string: sourceURL.trimmingCharacters(in: .whitespacesAndNewlines)) {
            append(url)
        }
        if let preview = await previewURL(for: entry) {
            if let raw = try? String(contentsOf: preview, encoding: .utf8) {
                append(URL(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)))
            }
            if entry.isWebPageArchive || entry.isStoreLinkArchive,
               let page = try? WebPageArchiveService.loadPage(at: preview) {
                append(URL(string: page.document.sourceURL))
                page.removeExtractedFiles()
            }
            if entry.isSocialPostArchive,
               let post = try? SocialPostArchiveService.loadArchive(at: preview, extractMedia: false) {
                append(URL(string: post.document.sourceURL))
                post.removeExtractedFiles()
            }
        }
        append(URL(string: entry.originalName.trimmingCharacters(in: .whitespacesAndNewlines)))
        return candidates
    }

    private func preferredSocialArchiveSource(in candidates: [URL]) -> URL? {
        let socialCandidates = candidates.filter { socialArchiveProvider(for: $0) != nil }
        if let exactInstagramStory = socialCandidates.first(where: {
            guard InstagramMediaService.isInstagramURL($0) else { return false }
            let link = InstagramMediaService.link(from: $0)
            if link.storyMediaID != nil { return true }
            if case .story = link.kind { return true }
            return false
        }) {
            return exactInstagramStory
        }
        return socialCandidates.first
    }

    func storedLinkURL(for entry: VaultEntry) async -> URL? {
        let candidates = await storedLinkCandidates(for: entry)
        return candidates.first(where: { socialArchiveProvider(for: $0) != nil }) ?? candidates.first
    }

    func socialArchiveProvider(for url: URL) -> String? {
        guard ShareAttachmentPolicy.isArchivablePostURL(url) else { return nil }
        if TweetMetadataService.isTweetURL(url) { return "X" }
        if InstagramMediaService.isInstagramURL(url) { return "Instagram" }
        if RedditMediaService.isRedditURL(url) { return "Reddit" }
        if TumblrMediaService.isTumblrURL(url) { return "Tumblr" }
        if ThreadsMediaService.isThreadsURL(url) { return "Threads" }
        if TikTokMediaService.isTikTokURL(url) { return "TikTok" }
        return nil
    }

    /// A failed archive reports the provider's own explanation when there is
    /// one. Instagram publishes the reason through oEmbed, so the activity log
    /// can say "restricted by region or age" or "no longer exists" instead of
    /// listing every possibility.
    func socialArchiveFailure(provider: String, url: URL) async -> VaultOperationError {
        var reason: String?
        var isResolverFixable = false
        if provider == "Instagram",
           let unavailability = await InstagramMediaService.unavailability(for: url) {
            reason = unavailability.message
            isResolverFixable = unavailability.isArchiveableWithResolver
        } else if provider == "Tumblr",
                  let tumblrReason = await TumblrMediaService.unavailabilityReason(for: url) {
            reason = tumblrReason
            isResolverFixable = true
        }
        guard let reason else { return .linkUnreachable(provider) }
        // Point at the fix instead of a dead end when the post is one an
        // authenticated session could reach and none is configured.
        let hint: String
        if provider == "Instagram", isResolverFixable, !(await InstagramWebSession.hasSession()) {
            hint = "\n\nSign in to Instagram in Context’s Settings, then try again."
        } else if isResolverFixable && !SocialResolver.isConfigured && provider != "Instagram" {
            hint = "\n\nAdd a Social Resolver in Settings to archive it."
        } else {
            hint = ""
        }
        return .linkWithheld(provider: provider, reason: reason + hint)
    }

    func importSocialLink(_ url: URL, sourceApplication: String? = nil) async {
        entryTransferState.clearSuppression(key: Self.socialLinkSweepOperationKey)
        guard let provider = socialArchiveProvider(for: url) else {
            await saveLink(url.absoluteString)
            return
        }
        let archiveLabel = Self.linkPathDescriptor(for: url) ?? url.absoluteString
        let operationID = entryTransferState.log(
            "Archiving \(provider) post",
            detail: archiveLabel,
            currentItemName: archiveLabel,
            previewURL: url,
            systemImage: "archivebox.fill"
        )
        guard let payload = await resolveGatedSharedMedia(from: url) else {
            entryTransferState.fail(operationID, error: VaultOperationError.linkUnreachable(provider))
            return
        }
        var archived = payload
        archived.capturedAt = archived.capturedAt ?? Date()
        archived.sourceApplication = archived.sourceApplication ?? sourceApplication
        let destination = selectedFolderID
        guard await importPayloads([archived], destinationFolderID: destination) else {
            entryTransferState.fail(operationID, error: VaultOperationError.importFailed(count: 1))
            return
        }
        entryTransferState.complete(operationID, label: "Archived: \(archiveLabel)", detail: "Saved as a \(provider) post")
    }

    func archiveInstagramPost(_ url: URL, destinationFolderID: UUID?) async -> Bool {
        guard InstagramMediaService.isInstagramURL(url),
              let payload = await resolveInstagramArchive(from: url, requiresVideo: InstagramMediaService.isVideoPostURL(url)) else { return false }
        return await importPayloads([payload], destinationFolderID: destinationFolderID)
    }

    func resolveInstagramArchive(from url: URL, requiresVideo: Bool) async -> ImportPayload? {
        for attempt in 0..<2 {
            guard !Task.isCancelled else { return nil }
            if attempt > 0 {
                do {
                    try await Task.sleep(for: .milliseconds(500))
                } catch {
                    return nil
                }
            }
            guard let media = await InstagramMediaService.fetchMedia(
                for: url,
                requiresVideo: requiresVideo
            ) else { continue }

            let originalLink = InstagramMediaService.link(from: url)
            let resolvedCanonicalURL = await InstagramMediaService.canonicalURL(for: url)
            let sourceURL = originalLink.storyMediaID == nil
                ? InstagramMediaService.canonicalRequestURL(resolvedCanonicalURL)
                : originalLink.canonicalURL
            let handle = media.author.caseInsensitiveCompare("Instagram") == .orderedSame
                ? nil
                : media.author
            // Instagram stopped publishing post media to logged-out clients, so
            // a reel can arrive as its preview image. Say so in the archive
            // instead of leaving a still that looks like a failed download.
            let text: String
            if !media.hasVideo, media.hasImages, InstagramMediaService.isVideoPostURL(url), !requiresVideo {
                let note = "Instagram no longer serves this video to logged-out apps, so Context saved the preview image and post details."
                text = media.caption.isEmpty ? note : "\(media.caption)\n\n\(note)"
            } else {
                text = media.caption
            }
            let post = SocialPostMetadata(
                platform: "Instagram",
                sourceURL: sourceURL,
                postID: media.postID,
                authorDisplayName: media.author,
                authorHandle: handle,
                authorProfileURL: handle.flatMap { URL(string: "https://www.instagram.com/\($0)/") },
                authorAvatarURL: media.authorAvatarURL,
                text: text,
                postedAt: media.postedAt,
                media: media.media
            )
            if let payload = await SocialPostArchiveService.makeImportPayload(
                from: post,
                requestHeaders: [
                    "Referer": "https://www.instagram.com/",
                    "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
                ]
            ) {
                return payload
            }
        }
        return nil
    }

    func canonicalPostURL(_ url: URL) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        components.query = nil
        components.fragment = nil
        return components.url ?? url
    }

    /// Checks if the entry's URL is an Instagram link.
    func isInstagramLink(_ entry: VaultEntry) -> Bool {
        guard entry.kind == .link else { return false }
        // Check from the resolved video URL domain or the stored link metadata
        if let videoURL = entry.linkResolvedVideoURL,
           videoURL.contains("cdninstagram") || videoURL.contains("instagram") {
            return true
        }
        return false
    }

    /// Downloads Instagram media with Referer header (required for CDN access).
    /// Uses WKWebView's cookie store for URLs that need authentication.
    func downloadInstagramMedia(
        url: URL,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async -> VaultDownloadedFile? {
        await VaultMediaDownloadService.download(
            from: url,
            headers: [
                "Referer": "https://www.instagram.com/",
                "User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"
            ],
            onProgress: onProgress
        )
    }
}
