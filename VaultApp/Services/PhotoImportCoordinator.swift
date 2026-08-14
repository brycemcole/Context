import Foundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

struct PhotoDeletionRequest: Identifiable, Equatable {
    let id = UUID()
    let assetIdentifiers: [String]
}

@MainActor
final class PhotoImportCoordinator: ObservableObject {
    @Published private(set) var queuedItemCount = 0
    @Published private(set) var deletionRequest: PhotoDeletionRequest?

    private struct Batch {
        let items: [PhotosPickerItem]
        let destinationFolderID: UUID?
    }

    private var batches: [Batch] = []
    private var drainTask: Task<Void, Never>?
    private var operationID: UUID?

    func enqueue(_ items: [PhotosPickerItem], destinationFolderID: UUID?, model: VaultViewModel) {
        guard !items.isEmpty else { return }
        batches.append(Batch(items: items, destinationFolderID: destinationFolderID))
        queuedItemCount += items.count
        model.syncStatus = "Import queue • \(queuedItemCount) item\(queuedItemCount == 1 ? "" : "s") waiting"
        guard drainTask == nil else { return }
        operationID = model.entryTransferState.log(
            "Importing Photos",
            detail: "\(queuedItemCount) item\(queuedItemCount == 1 ? "" : "s") queued",
            progress: 0,
            currentItemName: "Waiting for Photos",
            systemImage: "photo.on.rectangle.angled",
            cancellation: { [weak self] in self?.cancelDrain() }
        )
        drainTask = Task { await drain(model: model) }
    }

    func consumeDeletionRequest() {
        deletionRequest = nil
    }

    private func cancelDrain() {
        drainTask?.cancel()
        drainTask = nil
        batches.removeAll()
        queuedItemCount = 0
        operationID = nil
    }

    private func drain(model: VaultViewModel) async {
        var importedCount = 0
        var compressionSavings: Int64 = 0
        var assetIdentifiers: [String] = []

        while !batches.isEmpty {
            let batch = batches.removeFirst()

            for (index, item) in batch.items.enumerated() {
                guard !Task.isCancelled else { break }
                model.syncStatus = "Preparing import • \(queuedItemCount) remaining"
                if let operationID {
                    let completedCount = importedCount
                    let totalCount = completedCount + queuedItemCount
                    model.entryTransferState.update(
                        operationID,
                        detail: "Preparing item \(completedCount + 1) of \(totalCount)",
                        progress: totalCount == 0 ? 0 : Double(completedCount) / Double(totalCount),
                        currentItemName: "Photo or video \(index + 1)"
                    )
                }

                defer { queuedItemCount = max(0, queuedItemCount - 1) }
                guard let data = try? await item.loadTransferable(type: Data.self) else { continue }

                var effectiveData = data
                var contentType = item.supportedContentTypes.first ?? .data
                let initialExtension = contentType.preferredFilenameExtension ?? "bin"
                if contentType.conforms(to: .movie) || contentType.conforms(to: .video),
                   let result = try? await LargeMediaCompressionService.compressedVideoData(
                    data,
                    contentType: contentType,
                    originalName: "Video.\(initialExtension)"
                   ) {
                    effectiveData = result.data
                    contentType = result.contentType
                    compressionSavings += result.bytesSaved
                }

                let fileExtension = contentType.preferredFilenameExtension ?? "bin"
                let baseName = Date.now.formatted(.iso8601.year().month().day().time(includingFractionalSeconds: false))
                let kind = VaultStore.kind(for: contentType)
                let payload = ImportPayload(
                    data: effectiveData,
                    originalName: "\(kind == .video ? "Video" : "Photo")-\(baseName)-\(index + 1).\(fileExtension)",
                    contentType: contentType,
                    kind: kind,
                    sourceApplication: "Photos"
                )
                if let identifier = item.itemIdentifier { assetIdentifiers.append(identifier) }

                // Commit each Photos item immediately. This keeps the queue ordered
                // while allowing the first completed item to appear before the next
                // asset is decoded or encrypted.
                let didImport = await model.importPayloads(
                    [payload],
                    destinationFolderID: batch.destinationFolderID
                )
                if didImport { importedCount += 1 }
                if let operationID {
                    let remainingCount = max(0, queuedItemCount - 1)
                    let totalCount = importedCount + remainingCount
                    model.entryTransferState.update(
                        operationID,
                        detail: "Imported \(importedCount); \(remainingCount) remaining",
                        progress: totalCount == 0 ? 1 : Double(importedCount) / Double(totalCount),
                        currentItemName: payload.originalName
                    )
                }
            }
        }

        if compressionSavings > 0 {
            model.statusMessage = "Imported \(importedCount) item\(importedCount == 1 ? "" : "s") • Saved \(ByteCountFormatter.string(fromByteCount: compressionSavings, countStyle: .file)) with compression."
        } else if importedCount > 0 {
            model.statusMessage = "Imported \(importedCount) queued item\(importedCount == 1 ? "" : "s")."
        }
        if let operationID {
            model.entryTransferState.complete(
                operationID,
                label: "Imported Photos",
                detail: "\(importedCount) item\(importedCount == 1 ? "" : "s")"
            )
            self.operationID = nil
        }
        model.syncStatus = "Encrypted locally • iCloud finishing in background"
        if !assetIdentifiers.isEmpty {
            deletionRequest = PhotoDeletionRequest(assetIdentifiers: Array(Set(assetIdentifiers)))
        }
        drainTask = nil

        // An enqueue cannot interleave with the synchronous state changes above,
        // but restart defensively if a future implementation adds an await there.
        if !batches.isEmpty {
            drainTask = Task { await drain(model: model) }
        }
    }
}
