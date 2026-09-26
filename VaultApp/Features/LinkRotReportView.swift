import SwiftUI

/// The dead-link autopsy: every saved link the periodic health check flagged
/// as unreachable, with remedies — re-check it, find an existing Wayback
/// copy, request a fresh capture, or archive the page into the vault itself.
struct LinkRotReportView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    /// Opens a URL (usually a Wayback snapshot) in the in-app browser.
    var onOpenURL: (URL) -> Void = { _ in }

    @State private var busyEntryIDs = Set<UUID>()
    @State private var snapshots: [UUID: WaybackMachineService.Snapshot] = [:]
    @State private var availabilityChecked = Set<UUID>()

    private var entries: [VaultEntry] { model.unreachableLinkEntries }

    var body: some View {
        NavigationStack {
            Group {
                if entries.isEmpty {
                    ContentUnavailableView(
                        "No Dead Links",
                        systemImage: "link.badge.plus",
                        description: Text("Saved links that stop resolving will be listed here for rescue or archival.")
                    )
                } else {
                    List {
                        Section {
                            ForEach(entries) { entry in
                                row(entry)
                            }
                        } footer: {
                            Text("A link counts as dead only when its server answered 404 or 410. Rate limits, login walls, and network failures never flag a link.")
                        }
                    }
                }
            }
            .navigationTitle("Dead Links")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Close") { dismiss() } }
                ToolbarItem(placement: .primaryAction) {
                    Button("Re-check All") {
                        Task {
                            for entry in entries {
                                await model.recheckLinkHealth(for: entry)
                            }
                        }
                    }
                    .disabled(entries.isEmpty)
                }
            }
        }
    }

    private func row(_ entry: VaultEntry) -> some View {
        let isBusy = busyEntryIDs.contains(entry.id)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top) {
                Image(systemName: "link.slash")
                    .foregroundStyle(.red)
                VStack(alignment: .leading, spacing: 2) {
                    Text(VaultLinkHealthService.url(for: entry)?.host ?? entry.originalName)
                        .font(.body.weight(.semibold))
                        .lineLimit(1)
                    Text(VaultLinkHealthService.url(for: entry)?.path.isEmpty == false
                         ? VaultLinkHealthService.url(for: entry)!.path
                         : entry.originalName)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if let status = entry.linkLastStatusCode {
                    Text("HTTP \(status)")
                        .font(.caption2.monospacedDigit().weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 3)
                        .background(.red.opacity(0.12), in: Capsule())
                        .foregroundStyle(.red)
                }
            }

            if let checked = entry.linkLastCheckedAt {
                Text("Checked \(checked.formatted(.relative(presentation: .named)))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            HStack(spacing: 8) {
                Button {
                    Task { await recheck(entry) }
                } label: {
                    if isBusy {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("Re-check")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if let snapshot = snapshots[entry.id] {
                    Button {
                        onOpenURL(snapshot.url)
                    } label: {
                        Label("Open Archived Copy", systemImage: "clock.arrow.circlepath")
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                } else {
                    Button {
                        Task { await findSnapshot(entry) }
                    } label: {
                        Text(availabilityChecked.contains(entry.id) ? "Not Archived Yet" : "Check Archive")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy || availabilityChecked.contains(entry.id))

                    Button {
                        Task { await requestCapture(entry) }
                    } label: {
                        Label("Capture Now", systemImage: "square.and.arrow.down.fill")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
                }
            }
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button {
                Task { await archiveIntoVault(entry) }
            } label: {
                Label("Archive Full Page into Vault", systemImage: "doc.richtext")
            }
            if let url = VaultLinkHealthService.url(for: entry) {
                Button {
                    onOpenURL(url)
                } label: {
                    Label("Open Original", systemImage: "safari")
                }
            }
        }
    }

    private func recheck(_ entry: VaultEntry) async {
        busyEntryIDs.insert(entry.id)
        defer { busyEntryIDs.remove(entry.id) }
        await model.recheckLinkHealth(for: entry)
    }

    private func findSnapshot(_ entry: VaultEntry) async {
        guard let url = VaultLinkHealthService.url(for: entry) else { return }
        busyEntryIDs.insert(entry.id)
        defer { busyEntryIDs.remove(entry.id) }
        if let snapshot = await WaybackMachineService.closestSnapshot(for: url) {
            snapshots[entry.id] = snapshot
        }
        availabilityChecked.insert(entry.id)
    }

    private func requestCapture(_ entry: VaultEntry) async {
        busyEntryIDs.insert(entry.id)
        defer { busyEntryIDs.remove(entry.id) }
        await model.requestWaybackSnapshot(for: entry)
    }

    private func archiveIntoVault(_ entry: VaultEntry) async {
        busyEntryIDs.insert(entry.id)
        defer { busyEntryIDs.remove(entry.id) }
        await model.archiveFullPage(for: entry)
    }
}
