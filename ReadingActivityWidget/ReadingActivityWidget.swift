import ActivityKit
import SwiftUI
import WidgetKit

@main
struct ReadingActivityBundle: WidgetBundle {
    var body: some Widget {
        MangaReadingLiveActivity()
    }
}

struct MangaReadingLiveActivity: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: MangaReadingActivityAttributes.self) { context in
            MangaReadingLockScreenView(context: context)
                .activityBackgroundTint(.clear)
                .widgetURL(resumeURL(context.state))
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    MangaPagePreview(state: context.state, width: 40, cornerRadius: 6)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    Text(pageLabel(context.state))
                        .font(.headline.monospacedDigit())
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.attributes.seriesTitle)
                        .font(.headline)
                        .lineLimit(1)
                }
                DynamicIslandExpandedRegion(.bottom) {
                    VStack(alignment: .leading, spacing: 6) {
                        Text(context.state.chapterTitle)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        MangaReadingProgress(state: context.state)
                    }
                }
            } compactLeading: {
                MangaPagePreview(state: context.state, width: 16, cornerRadius: 3)
            } compactTrailing: {
                Text("p\(context.state.page + 1)")
                    .font(.caption.monospacedDigit())
            } minimal: {
                MangaPagePreview(state: context.state, width: 16, cornerRadius: 3)
            }
            .widgetURL(resumeURL(context.state))
        }
    }

    private func resumeURL(_ state: MangaReadingActivityAttributes.ContentState) -> URL {
        MangaReadingResume(entryID: state.entryID, page: state.page).url
    }
}

private func pageLabel(_ state: MangaReadingActivityAttributes.ContentState) -> String {
    state.pageCount > 0 ? "\(state.page + 1)/\(state.pageCount)" : "p\(state.page + 1)"
}

private struct MangaReadingLockScreenView: View {
    let context: ActivityViewContext<MangaReadingActivityAttributes>

    var body: some View {
        HStack(spacing: 14) {
            MangaPagePreview(state: context.state, width: 48, cornerRadius: 8)
            VStack(alignment: .leading, spacing: 4) {
                Text(context.attributes.seriesTitle)
                    .font(.headline)
                    .lineLimit(1)
                Text("\(context.state.chapterTitle) • Page \(pageLabel(context.state))")
                    .font(.subheadline.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                MangaReadingProgress(state: context.state)
            }
            Spacer(minLength: 0)
            Image(systemName: "arrow.uturn.backward.circle.fill")
                .font(.title2)
                .foregroundStyle(.secondary)
        }
        .padding(16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background {
            Color.clear.glassEffect(.regular, in: .rect(cornerRadius: 24, style: .continuous))
        }
    }
}

private struct MangaReadingProgress: View {
    let state: MangaReadingActivityAttributes.ContentState

    var body: some View {
        ProgressView(value: Double(min(state.page + 1, max(1, state.pageCount))), total: Double(max(1, state.pageCount)))
            .tint(.accentColor)
    }
}

private struct MangaPagePreview: View {
    let state: MangaReadingActivityAttributes.ContentState
    let width: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        Group {
            if let name = state.previewName,
               let url = MangaReadingPreviewStore.url(named: name),
               let image = UIImage(contentsOfFile: url.path) {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFill()
            } else {
                shape.fill(.white.opacity(0.12))
            }
        }
        .frame(width: width, height: width * 1.42)
        .clipShape(shape)
        .overlay(shape.strokeBorder(.white.opacity(0.18), lineWidth: 0.5))
    }
}
