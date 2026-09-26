import ActivityKit
import Foundation
import ImageIO
import UIKit

@MainActor
final class MangaReadingActivityController {
    static let shared = MangaReadingActivityController()
    static let enabledDefaultsKey = "manga.liveActivity"

    private var activity: Activity<MangaReadingActivityAttributes>?
    private var generation = 0

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    func show(series: String, state: MangaReadingActivityAttributes.ContentState, pageURL: URL?) async {
        guard Self.isEnabled, ActivityAuthorizationInfo().areActivitiesEnabled else { return }
        generation += 1
        let requestGeneration = generation
        var state = state
        if let pageURL {
            state.previewName = await Self.writePreview(from: pageURL, name: "\(state.entryID.uuidString)-\(state.page).jpg")
        }
        guard requestGeneration == generation else { return }
        let content = ActivityContent(state: state, staleDate: nil)
        if let activity, activity.activityState == .active, activity.attributes.seriesTitle == series {
            guard activity.content.state != state else { return }
            let id = activity.id
            Task { await Self.update(id: id, content: content) }
            return
        }
        endAll()
        activity = try? Activity.request(
            attributes: MangaReadingActivityAttributes(seriesTitle: series),
            content: content
        )
    }

    func end() {
        generation += 1
        guard let activity else { return }
        self.activity = nil
        let id = activity.id
        Task { await Self.end(id: id, policy: .default) }
    }

    func endAll() {
        generation += 1
        activity = nil
        for id in Activity<MangaReadingActivityAttributes>.activities.map(\.id) {
            Task { await Self.end(id: id, policy: .immediate) }
        }
    }

    func disable() {
        endAll()
        if let directory = MangaReadingPreviewStore.directory {
            try? FileManager.default.removeItem(at: directory)
        }
    }

    private nonisolated static func writePreview(from pageURL: URL, name: String) async -> String? {
        guard let directory = MangaReadingPreviewStore.directory,
              let source = CGImageSourceCreateWithURL(pageURL as CFURL, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 200,
              ] as CFDictionary),
              let data = UIImage(cgImage: thumbnail).jpegData(compressionQuality: 0.75)
        else { return nil }
        let fileManager = FileManager.default
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
            try data.write(to: directory.appendingPathComponent(name), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        } catch { return nil }
        for stale in (try? fileManager.contentsOfDirectory(atPath: directory.path)) ?? [] where stale != name {
            try? fileManager.removeItem(at: directory.appendingPathComponent(stale))
        }
        return name
    }

    private nonisolated static func update(id: String, content: ActivityContent<MangaReadingActivityAttributes.ContentState>) async {
        await Activity<MangaReadingActivityAttributes>.activities.first { $0.id == id }?.update(content)
    }

    private nonisolated static func end(id: String, policy: ActivityUIDismissalPolicy) async {
        guard let activity = Activity<MangaReadingActivityAttributes>.activities.first(where: { $0.id == id }) else { return }
        await activity.end(activity.content, dismissalPolicy: policy)
    }
}
