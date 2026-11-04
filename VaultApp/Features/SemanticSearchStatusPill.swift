import SwiftUI

/// Shows smart-search model download and indexing progress beside the search filters.
struct SemanticSearchStatusPill: View {
    @ObservedObject var search: VaultSemanticSearch
    var retry: () -> Void

    var body: some View {
        switch search.phase {
        case .downloading(let part, let fraction):
            pill(part == .text ? "Getting smart search" : "Getting photo search", fraction: fraction)
        case .preparing:
            pill("Starting smart search", fraction: nil)
        case .indexing(let done, let total):
            pill("Indexing \(done.formatted())/\(total.formatted())", fraction: total > 0 ? Double(done) / Double(total) : nil)
        case .failed(let message):
            Button(action: retry) {
                Label("Smart search paused", systemImage: "arrow.clockwise")
                    .font(.subheadline.weight(.semibold))
                    .vaultCompactPillLabel()
            }
            .buttonStyle(.glass)
            .accessibilityHint(message)
            .accessibilityIdentifier("SemanticSearchRetry")
        case .off, .ready, .unsupported:
            EmptyView()
        }
    }

    private func pill(_ title: String, fraction: Double?) -> some View {
        HStack(spacing: 6) {
            if let fraction {
                Gauge(value: fraction) { EmptyView() }
                    .gaugeStyle(.accessoryCircularCapacity)
                    .scaleEffect(0.32)
                    .frame(width: 16, height: 16)
            } else {
                ProgressView().controlSize(.mini)
            }
            Text(title)
                .font(.subheadline.weight(.semibold))
                .monospacedDigit()
                .contentTransition(.numericText())
        }
        .vaultCompactPillLabel()
        .padding(.vertical, 7)
        .glassEffect(.regular, in: .capsule)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("SemanticSearchStatus")
    }
}
