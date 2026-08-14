import Foundation
import UIKit

enum ContextQuickActions {
    static let openSafeType = "com.bryce.vault.open-safe"
    private static let pendingEgressBootKey = "security.pendingEgressBoot"

    static func isOpenSafe(_ shortcutItem: UIApplicationShortcutItem) -> Bool {
        shortcutItem.type == openSafeType
    }

    static func markEgressBootPending(defaults: UserDefaults = .standard) {
        defaults.set(true, forKey: pendingEgressBootKey)
    }

    static func consumePendingEgressBoot(defaults: UserDefaults = .standard) -> Bool {
        guard defaults.bool(forKey: pendingEgressBootKey) else { return false }
        defaults.removeObject(forKey: pendingEgressBootKey)
        return true
    }
}

final class ContextAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        // Reattaches any background transfers that outlived the last launch.
        VaultBackgroundDownloader.shared.activate()
        return true
    }

    /// iOS relaunches the app here when background downloads finish while it
    /// was suspended. The handler must be called once the session drains.
    func application(
        _ application: UIApplication,
        handleEventsForBackgroundURLSession identifier: String,
        completionHandler: @escaping () -> Void
    ) {
        guard identifier == VaultBackgroundDownloader.sessionIdentifier else {
            completionHandler()
            return
        }
        VaultBackgroundDownloader.shared.setSystemCompletionHandler(completionHandler)
        VaultBackgroundDownloader.shared.activate()
    }

    func application(
        _ application: UIApplication,
        configurationForConnecting connectingSceneSession: UISceneSession,
        options: UIScene.ConnectionOptions
    ) -> UISceneConfiguration {
        if let shortcut = options.shortcutItem, ContextQuickActions.isOpenSafe(shortcut) {
            ContextQuickActions.markEgressBootPending()
        }
        let configuration = UISceneConfiguration(name: nil, sessionRole: connectingSceneSession.role)
        configuration.delegateClass = ContextSceneDelegate.self
        return configuration
    }

    func application(
        _ application: UIApplication,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let handled = ContextQuickActions.isOpenSafe(shortcutItem)
        if handled { ContextQuickActions.markEgressBootPending() }
        completionHandler(handled)
    }
}

final class ContextSceneDelegate: NSObject, UIWindowSceneDelegate {
    func windowScene(
        _ windowScene: UIWindowScene,
        performActionFor shortcutItem: UIApplicationShortcutItem,
        completionHandler: @escaping (Bool) -> Void
    ) {
        let handled = ContextQuickActions.isOpenSafe(shortcutItem)
        if handled { ContextQuickActions.markEgressBootPending() }
        completionHandler(handled)
    }
}
