import SwiftUI

/// Read-only report of missing chapter numbers across the manga shelf.
/// Detection is pure `MangaGapDetector` logic; this view only presents it.
struct MangaGapReportView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let folders: [VaultFolder]

    private var reports: [MangaGapDetector.SeriesReport] {
        MangaGapDetector.reports(folders: folders, entries: model.manifest.entries)
    }

    var body: some View {
        NavigationStack {
            Group {
                if reports.isEmpty {
                    ContentUnavailableView(
                        "No Gaps Found",
                        systemImage: "checkmark.seal",
                        description: Text("Every followed series has an unbroken run from chapter 1 to its latest chapter.")
                    )
                } else {
                    List {
                        ForEach(reports) { report in
                            VStack(alignment: .leading, spacing: 6) {
                                HStack {
                                    Image(systemName: report.folder.displayIconName)
                                        .foregroundStyle(.secondary)
                                    Text(report.folder.name)
                                        .font(.body.weight(.semibold))
                                    Spacer()
                                    Text("\(report.presentNumbers.count) in library")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                ForEach(report.missing, id: \.label) { range in
                                    Label(range.label, systemImage: "questionmark.square.dashed")
                                        .font(.subheadline.monospacedDigit())
                                        .foregroundStyle(.orange)
                                }
                            }
                            .padding(.vertical, 2)
                        }
                    }
                }
            }
            .navigationTitle("Missing Chapters")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
            }
        }
    }
}
