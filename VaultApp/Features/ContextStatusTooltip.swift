import SwiftUI

/// Glass tooltip shown at the top of the screen when the user taps the
/// activity icon. Replaces the old always-on bottom status bar.
struct ContextStatusTooltip: View {
    @ObservedObject var model: VaultViewModel
    @ObservedObject var transferState: VaultEntryTransferState
    let showActivity: () -> Void
    let onDismiss: () -> Void

    private var message: String {
        model.statusMessage
            ?? (transferState.activeOperationCount > 0 ? transferState.status : "No recent activity")
    }

    var body: some View {
        HStack(spacing: 12) {
            if transferState.activeOperationCount > 0 {
                ProgressView()
                    .controlSize(.small)
            } else if model.statusMessage != nil {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(.green)
            } else {
                Image(systemName: "info.circle")
                    .foregroundStyle(.secondary)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(message)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(2)
                if let progress = transferState.progress {
                    ProgressView(value: progress)
                        .accessibilityLabel("Operation progress")
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if !transferState.operations.isEmpty {
                Button("Activity", action: showActivity)
                    .buttonStyle(.glass)
                    .controlSize(.small)
            }

            if let undoLabel = model.undoLabel, transferState.activeOperationCount == 0 {
                Button(undoLabel) { model.undoLastAction() }
                    .buttonStyle(.glassProminent)
                    .controlSize(.small)
            }

            Button {
                onDismiss()
            } label: {
                Image(systemName: "xmark")
                    .font(.subheadline.weight(.semibold))
                    .frame(width: 20, height: 20)
            }
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss status")
        }
        .padding(.leading, 16)
        .padding(.trailing, 10)
        .padding(.vertical, 10)
        .glassEffect(.regular, in: .rect(cornerRadius: 18))
        .accessibilityElement(children: .contain)
        .transition(.move(edge: .top).combined(with: .opacity))
        .simultaneousGesture(
            DragGesture(minimumDistance: 20)
                .onEnded { value in
                    let vertical = value.translation.height
                    guard vertical < -30, abs(vertical) > abs(value.translation.width) else { return }
                    onDismiss()
                }
        )
    }
}
