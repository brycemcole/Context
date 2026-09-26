import CoreTransferable
import Foundation
import Photos
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PhotoDeletionRequest: Identifiable, Equatable {
    let id = UUID()
    let assetIdentifiers: [String]
}

struct PhotoImportFile: Transferable, Sendable {
    let url: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .data) { received in
            try await copy(from: received.file)
        }
    }

    @concurrent
    static func copy(from source: URL) async throws -> PhotoImportFile {
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("ContextImports/Photos", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        do {
            let url = directory.appendingPathComponent(source.lastPathComponent)
            try FileManager.default.copyItem(at: source, to: url)
            try FileManager.default.setAttributes([.protectionKey: FileProtectionType.complete], ofItemAtPath: url.path)
            try Task.checkCancellation()
            return PhotoImportFile(url: url)
        } catch {
            VaultPrivacyLog.failure("photo import failed", error: error, category: "import")
            try? FileManager.default.removeItem(at: directory)
            throw error
        }
    }
}

@MainActor
final class PhotoImportCoordinator: ObservableObject {
    @Published private(set) var queuedItemCount = 0
    @Published private(set) var deletionRequest: PhotoDeletionRequest?

    /// One picked photo or video, carrying the activity-row identity it was
    /// given at enqueue time so per-item cancel can find it later.
    private struct PendingItem {
        let id = UUID()
        let pickerItem: PhotosPickerItem
    }

    private struct Batch {
        let items: [PendingItem]
        let destinationFolderID: UUID?
    }

    private var batches: [Batch] = []
    private var cancelledPendingIDs: Set<UUID> = []
    private var hydrationTask: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?
    private var operationID: UUID?

    func enqueue(_ items: [PhotosPickerItem], destinationFolderID: UUID?, model: VaultViewModel) {
        guard !items.isEmpty else { return }
        batches.append(Batch(items: items.map(PendingItem.init(pickerItem:)), destinationFolderID: destinationFolderID))
        queuedItemCount += items.count
        model.syncStatus = "Import queue • \(queuedItemCount) item\(queuedItemCount == 1 ? "" : "s") waiting"
        startDrain(model: model)
    }

    func consumeDeletionRequest() {
        deletionRequest = nil
    }

    private func startDrain(model: VaultViewModel) {
        guard drainTask == nil, !batches.isEmpty else { return }
        let pending = batches.flatMap(\.items)
        operationID = model.entryTransferState.log(
            "Importing Photos",
            detail: "\(queuedItemCount) item\(queuedItemCount == 1 ? "" : "s") queued",
            progress: 0,
            currentItemName: "Loading from Photos",
            systemImage: "photo.on.rectangle.angled",
            cancellation: { [weak self] in self?.cancelDrain() }
        )
        if let operationID {
            model.entryTransferState.setItems(
                operationID,
                pending.map { VaultEntryTransferState.Operation.Item(id: $0.id, name: "Photo") }
            )
            for item in pending {
                model.entryTransferState.setItemCancellation(operationID, item.id) { [weak self] in
                    self?.userCancelledPending(item.id)
                }
            }
            hydrateMetadata(for: pending, operationID: operationID, model: model)
        }
        drainTask = Task { await drain(model: model) }
    }

    /// Resolves each picked item's PHAsset to fill in the row's display name,
    /// media kind, byte size, and thumbnail source.
    private func hydrateMetadata(for pending: [PendingItem], operationID: UUID, model: VaultViewModel) {
        let identifiers = pending.compactMap { pendingItem -> (UUID, String)? in
            guard let identifier = pendingItem.pickerItem.itemIdentifier else { return nil }
            return (pendingItem.id, identifier)
        }
        hydrationTask?.cancel()
        hydrationTask = Task {
            let metadata = await Task.detached(priority: .utility) {
                identifiers.compactMap { entry -> (UUID, String, String, Int64)? in
                    guard let asset = PHAsset.fetchAssets(withLocalIdentifiers: [entry.1], options: nil).firstObject else { return nil }
                    let resources = PHAssetResource.assetResources(for: asset)
                    let primary = resources.first { $0.type == .photo } ?? resources.first { $0.type == .video } ?? resources.first
                    let byteCount = primary.flatMap { $0.value(forKey: "fileSize") as? Int64 } ?? 0
                    let isVideo = asset.mediaType == .video || resources.contains { $0.type == .video }
                    return (entry.0, primary?.originalFilename ?? "", isVideo ? "Video" : "Photo", byteCount)
                }
            }.value
            guard !Task.isCancelled else { return }
            let assetIDByID = Dictionary(uniqueKeysWithValues: identifiers)
            let updates = metadata.map { itemID, filename, kind, byteCount in
                VaultEntryTransferState.Operation.ItemUpdate(
                    id: itemID,
                    name: filename.isEmpty ? (kind == "Video" ? "Video" : "Photo") : filename,
                    kind: kind,
                    byteCount: byteCount > 0 ? byteCount : nil,
                    preview: assetIDByID[itemID].map { VaultEntryTransferState.Operation.ItemPreview.photoAsset($0) }
                )
            }
            model.entryTransferState.updateItems(operationID, updates)
        }
    }

    private func userCancelledPending(_ pendingID: UUID) {
        cancelledPendingIDs.insert(pendingID)
        queuedItemCount = max(0, queuedItemCount - 1)
    }

    private func cancelDrain() {
        drainTask?.cancel()
        hydrationTask?.cancel()
        batches.removeAll()
        cancelledPendingIDs.removeAll()
        queuedItemCount = 0
        operationID = nil
    }

    private func drain(model: VaultViewModel) async {
        let operationID = self.operationID
        var importedCount = 0
        var completedCount = 0
        var failedCount = 0
        var assetIdentifiers: [String] = []
        model.beginMediaImportBatch()
        defer {
            model.endMediaImportBatch()
            drainTask = nil
            hydrationTask = nil
            if self.operationID == operationID { self.operationID = nil }
            startDrain(model: model)
        }

        while !Task.isCancelled, !batches.isEmpty {
            let batch = batches.removeFirst()
            var importedIDs = Set<UUID>()
            // Videos are the heavy tail of a photo pick. Starting them first
            // keeps the fixed lane count from idling behind a long tail of
            // small photos.
            let orderedItems = batch.items.enumerated().map { entry in
                let contentType = entry.element.pickerItem.supportedContentTypes.first ?? .data
                let isVideo = contentType.conforms(to: .movie) || contentType.conforms(to: .video)
                return (offset: entry.offset, item: entry.element, isVideo: isVideo)
            }.sorted { $0.isVideo && !$1.isVideo }
            await VaultLocalImportScheduler.run(count: orderedItems.count) { index in
                let lane = orderedItems[index]
                let pending = lane.item
                guard !self.cancelledPendingIDs.contains(pending.id) else { return }
                let item = pending.pickerItem
                let contentType = item.supportedContentTypes.first ?? .data
                let isVideo = lane.isVideo
                let fileExtension = contentType.preferredFilenameExtension ?? "bin"
                let baseName = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
                let name = "\(isVideo ? "Video" : "Photo")-\(baseName)-\(lane.offset + 1).\(fileExtension)"
                if let operationID {
                    model.entryTransferState.beginItem(operationID, pending.id)
                    model.entryTransferState.update(operationID, currentItemName: name)
                }
                do {
                    var byteCount: Int64?
                    let ids = try await model.importLocalFile(
                        destinationFolderID: batch.destinationFolderID,
                        sourceApplication: "Photos",
                        compressionChoice: isVideo ? .storageDefault : nil
                    ) {
                        guard let file = try await item.loadTransferable(type: PhotoImportFile.self) else {
                            throw VaultError.unreadableFile(URL(fileURLWithPath: name))
                        }
                        let attributes = try? FileManager.default.attributesOfItem(atPath: file.url.path)
                        byteCount = attributes?[.size] as? Int64
                        return VaultLocalImportFile(
                            url: file.url,
                            originalName: name,
                            contentType: contentType,
                            cleanupDirectory: file.url.deletingLastPathComponent()
                        )
                    }
                    if let operationID, let byteCount {
                        model.entryTransferState.updateItem(operationID, pending.id, byteCount: byteCount)
                    }
                    importedIDs.formUnion(ids)
                    importedCount += ids.count
                    if !ids.isEmpty, let identifier = item.itemIdentifier { assetIdentifiers.append(identifier) }
                    if let operationID {
                        model.entryTransferState.finishItem(operationID, pending.id, state: .completed)
                    }
                } catch is CancellationError {
                    if let operationID {
                        model.entryTransferState.finishItem(operationID, pending.id, state: .cancelled)
                    }
                } catch {
                    VaultPrivacyLog.failure("photo import item failed", error: error, category: "import")
                    failedCount += 1
                    if let operationID {
                        model.entryTransferState.finishItem(operationID, pending.id, state: .failed)
                    }
                }
                guard !Task.isCancelled else { return }
                completedCount += 1
                self.queuedItemCount = max(0, self.queuedItemCount - 1)
                if let operationID {
                    let totalCount = completedCount + self.queuedItemCount
                    model.entryTransferState.update(
                        operationID,
                        detail: "Imported \(importedCount); \(self.queuedItemCount) remaining",
                        progress: totalCount == 0 ? 1 : Double(completedCount) / Double(totalCount),
                        currentItemName: name
                    )
                }
            }
            model.finishLocalImports(importedIDs, destinationFolderID: batch.destinationFolderID)
        }

        if !assetIdentifiers.isEmpty {
            let previous = deletionRequest?.assetIdentifiers ?? []
            deletionRequest = PhotoDeletionRequest(assetIdentifiers: Array(Set(previous + assetIdentifiers)))
        }
        guard !Task.isCancelled else { return }
        if let operationID {
            if importedCount == 0 && failedCount > 0 {
                model.entryTransferState.fail(
                    operationID,
                    error: VaultImportFailure(message: "\(failedCount) item\(failedCount == 1 ? "" : "s") could not be imported from Photos.")
                )
            } else {
                model.entryTransferState.complete(operationID, label: "Imported Photos", detail: Self.summary(imported: importedCount, failed: failedCount, cancelled: cancelledPendingIDs.count))
                if failedCount > 0 {
                    model.entryTransferState.fail(
                        "Photo import failed",
                        error: VaultImportFailure(message: "\(failedCount) item\(failedCount == 1 ? "" : "s") could not be imported from Photos.")
                    )
                }
            }
        } else if failedCount > 0 {
            model.recordImportFailure("\(failedCount) item\(failedCount == 1 ? "" : "s") could not be imported from Photos.")
        }
        model.statusMessage = "Imported \(importedCount) queued item\(importedCount == 1 ? "" : "s")."
        cancelledPendingIDs.removeAll()
    }

    private static func summary(imported: Int, failed: Int, cancelled: Int) -> String {
        var parts = ["\(imported) imported"]
        if failed > 0 { parts.append("\(failed) failed") }
        if cancelled > 0 { parts.append("\(cancelled) skipped") }
        return parts.joined(separator: "; ")
    }
}
