import SwiftUI
import UIKit

@main
struct VaultApp: App {
    @UIApplicationDelegateAdaptor(ContextAppDelegate.self) private var appDelegate
    @StateObject private var model = VaultViewModel()
    @Environment(\.scenePhase) private var scenePhase
    @AppStorage(ContextSecurityPolicy.concealInSwitcherDefaultsKey) private var concealInSwitcher = true

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .overlay {
                    if scenePhase != .active, shouldConcealContent {
                        HiddenContentCurtain(showsHiddenGlyph: model.isHiddenFolderSelected)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(
                    for: UIApplication.userDidTakeScreenshotNotification
                )) { _ in
                    model.noteScreenshotTaken()
                }
                .onReceive(NotificationCenter.default.publisher(
                    for: UIScreen.capturedDidChangeNotification
                )) { _ in
                    model.updateScreenCaptureState(UIScreen.main.isCaptured)
                }
                .task { model.updateScreenCaptureState(UIScreen.main.isCaptured) }
                .task { attachIntentRouter() }
        }
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .active:
                Task {
                    await Task.yield()
                    await model.applicationDidBecomeActive()
                }
            case .background:
                model.applicationDidEnterBackground()
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }

    /// Hidden folders are always concealed. Everything else follows the
    /// preference, which defaults to concealing an unlocked session so vault
    /// content does not sit in the app switcher snapshot.
    private var shouldConcealContent: Bool {
        if model.isHiddenFolderSelected { return true }
        return concealInSwitcher && model.isUnlocked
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
