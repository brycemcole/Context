import SwiftUI
import UIKit

@main
struct VaultApp: App {
    @UIApplicationDelegateAdaptor(ContextAppDelegate.self) private var appDelegate
    @StateObject private var model = VaultViewModel()
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage(ContextHighlightColor.defaultsKey) private var highlightColor: ContextHighlightColor = .blue

    init() {
        SocialResolver.applyLaunchOverrides()
    }

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .accentColor(highlightColor.color)
                .tint(highlightColor.color)
                .modifier(VaultPrivacyCurtain(model: model))
                .onReceive(NotificationCenter.default.publisher(
                    for: UIApplication.userDidTakeScreenshotNotification
                )) { _ in
                    model.noteScreenshotTaken()
                }
                .onReceive(NotificationCenter.default.publisher(
                    for: UIScreen.capturedDidChangeNotification
                )) { _ in
                    model.updateScreenCaptureState(isAnyScreenCaptured())
                }
                .task { model.updateScreenCaptureState(isAnyScreenCaptured()) }
                .task { attachIntentRouter() }
                .onOpenURL { url in
                    if let resume = MangaReadingResume(url: url) { model.pendingMangaResume = resume }
                }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                VaultPrivacyLog.event("scene active", category: "lifecycle")
                Task {
                    await Task.yield()
                    await model.applicationDidBecomeActive()
                }
            case .background:
                VaultPrivacyLog.event("scene background", category: "lifecycle")
                model.applicationDidEnterBackground()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }

    /// Screen capture state across every connected scene's screen. `UIScreen.main`
    /// is deprecated and wrong for multi-scene or external-display setups.
    @MainActor
    private func isAnyScreenCaptured() -> Bool {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .contains { $0.screen.isCaptured }
    }

    /// Routes Shortcuts and Siri requests into the live view model. Intents can
    /// fire before the scene exists, so the router buffers until this attaches.
    private func attachIntentRouter() {
        ContextIntentRouter.shared.attach { request in
            switch request {
            case .search(let query):
                model.pendingSearchQuery = query
            case .openInput:
                model.openInputFolder()
            case .lock:
                model.requireSessionAuthentication()
            }
        }
    }
}

private struct VaultPrivacyCurtain: ViewModifier {
    @ObservedObject var model: VaultViewModel
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(ContextSecurityPolicy.concealInSwitcherDefaultsKey) private var concealInSwitcher = true

    func body(content: Content) -> some View {
        content.overlay {
            if scenePhase == .background,
               model.isHiddenFolderSelected || (concealInSwitcher && model.isUnlocked) {
                HiddenContentCurtain(showsHiddenGlyph: model.isHiddenFolderSelected)
                    .accessibilityIdentifier("PrivacyCurtain")
                    .transition(.identity)
            }
        }
    }
}

private struct HiddenContentCurtain: View {
    var showsHiddenGlyph = true

    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            Image(systemName: showsHiddenGlyph ? "eye.slash.fill" : "lock.fill")
                .font(.system(size: 40, weight: .semibold))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
        }
        .zIndex(100_000)
    }
}

enum ContextHighlightColor: String, CaseIterable, Identifiable {
    case blue, green, forest, orange, pink, purple, teal

    static let defaultsKey = "appearance.highlightColor"

    var id: String { rawValue }
    var title: String { rawValue.capitalized }

    var color: Color {
        switch self {
        case .blue: .blue
        case .green: .green
        case .forest: Color(red: 31.0 / 255.0, green: 122.0 / 255.0, blue: 92.0 / 255.0)
        case .orange: .orange
        case .pink: Color(red: 1.0, green: 109.0 / 255.0, blue: 177.0 / 255.0)
        case .purple: .purple
        case .teal: .teal
        }
    }
}
