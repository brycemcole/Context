import SwiftUI
import UIKit

struct SMBRemoteBrowserContent: View {
    @ObservedObject var controller: SMBMountController
    let openFile: (SMBRemoteItem) -> Void

    var body: some View {
        Group {
            if let items = controller.currentItems {
                if items.isEmpty {
                    ContentUnavailableView {
                        Label("Network Folder Is Empty", systemImage: "network")
                    } description: {
                        Text(controller.currentError ?? "No files or folders were returned by this SMB location.")
                    } actions: {
                        Button("Refresh SMB") { Task { await controller.refreshSelected() } }
                            .buttonStyle(.glass)
                    }
                    .padding(.top, 80)
                } else {
                    LazyVStack(spacing: 0) {
                        if controller.isRefreshingCurrent {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Refreshing SMB…")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                            }
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                            .transition(.opacity)
                        } else if let error = controller.currentError {
                            HStack(spacing: 8) {
                                Image(systemName: "wifi.exclamationmark")
                                Text(error).lineLimit(2)
                                Spacer()
                                Button("Retry") { Task { await controller.refreshSelected() } }
                            }
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 18)
                            .padding(.vertical, 8)
                        }
                        ForEach(items) { item in
                            itemRow(item)
                            Divider().padding(.leading, 72)
                        }
                    }
                    .accessibilityIdentifier("SMBItemList")
                }
            } else if controller.isRefreshingCurrent {
                VStack(spacing: 14) {
                    ProgressView()
                    Text("Connecting to \(controller.selectedMount?.displayName ?? "SMB")…")
                        .font(.headline)
                    Text("Context is requesting one complete directory snapshot. Items appear together when it finishes.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 36)
                .padding(.top, 100)
                .accessibilityIdentifier("SMBLoadingState")
            } else {
                ContentUnavailableView {
                    Label("SMB Unavailable", systemImage: "network.slash")
                } description: {
                    Text(controller.currentError ?? "Context could not reach this network folder.")
                } actions: {
                    Button("Refresh SMB") { Task { await controller.refreshSelected() } }
                        .buttonStyle(.glassProminent)
                }
                .padding(.top, 80)
                .accessibilityIdentifier("SMBUnavailableState")
            }
        }
    }

    private func itemRow(_ item: SMBRemoteItem) -> some View {
        let metadata = controller.metadata(for: item)
        return Button {
            if item.isDirectory { controller.openDirectory(item) }
            else { openFile(item) }
        } label: {
            HStack(spacing: 14) {
                SMBRemoteItemIcon(
                    item: item,
                    previewData: controller.previewData(for: item),
                    isLoadingPreview: controller.isLoadingPreview(item)
                )

                VStack(alignment: .leading, spacing: 3) {
                    Text(metadata?.title ?? item.cleanDisplayName)
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text(detailLine(for: item, metadata: metadata))
                        .lineLimit(1)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if controller.isDownloading(item) {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: item.isDirectory ? "chevron.right" : "arrow.down.circle")
                        .foregroundStyle(.tertiary)
                }
            }
            .padding(.horizontal, 18)
            .padding(.vertical, 8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(controller.isDownloading(item))
        .task(id: item.id) {
            await controller.loadPreviewIfNeeded(item)
        }
        .accessibilityLabel(item.isDirectory ? "Folder, \(item.name)" : (metadata?.title ?? item.cleanDisplayName))
        .accessibilityValue(detailLine(for: item, metadata: metadata))
    }

    private func detailLine(for item: SMBRemoteItem, metadata: SMBMediaMetadata?) -> String {
        if item.isDirectory { return item.displaySize }
        var parts: [String] = []
        if let show = metadata?.show { parts.append(show) }
        if let episode = metadata?.episodeLabel { parts.append(episode) }
        if let duration = metadata?.durationLabel { parts.append(duration) }
        if let resolution = item.resolutionLabel { parts.append(resolution) }
        parts.append(item.displaySize)
        if metadata == nil, let modifiedAt = item.modifiedAt {
            parts.append(modifiedAt.formatted(date: .abbreviated, time: .omitted))
        }
        return parts.joined(separator: " • ")
    }
}

private struct SMBRemoteItemIcon: View {
    let item: SMBRemoteItem
    let previewData: Data?
    let isLoadingPreview: Bool

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 12)
                .fill(Color(.secondarySystemFill))

            if let previewData, let image = UIImage(data: previewData) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 48, height: 48)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
            } else if isLoadingPreview {
                ProgressView().controlSize(.small)
            } else {
                Image(systemName: item.systemImage)
                    .font(.title2)
                    .foregroundStyle(item.isDirectory ? Color.accentColor : Color.secondary)
            }
        }
        .frame(width: 48, height: 48)
        .accessibilityHidden(true)
    }
}
