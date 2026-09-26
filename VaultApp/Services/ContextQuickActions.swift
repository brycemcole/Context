import BackgroundTasks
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

/// Registers the opportunistic maintenance task iOS uses to run the local
/// storage reclaim pass while the app is not on screen.
///
/// The vault key only exists while a session is unlocked, so the task is
/// queued here and the view model decides what it can actually do. A run that
/// arrives when the vault is locked finishes immediately rather than holding
/// the budget.
enum ContextBackgroundMaintenance {
    static let storageReclaimIdentifier = "com.bryce.vault.storage-reclaim"
    static let storageReclaimRequest = Notification.Name("com.bryce.vault.storageReclaimRequested")

    /// Hands a background task to exactly one owner. Whoever takes the claim
    /// completes it; the fallback does so if the app never reached a live
    /// session, because a task left incomplete costs every later request.
    final class Claim: @unchecked Sendable {
        private let lock = NSLock()
        private var task: BGTask?

        init(_ task: BGTask) {
            self.task = task
        }

        func take() -> BGTask? {
            lock.lock()
            defer { lock.unlock() }
            let taken = task
            task = nil
            return taken
        }
    }

    static func register() {
        BGTaskScheduler.shared.register(
            forTaskWithIdentifier: storageReclaimIdentifier,
            using: nil
        ) { task in
            scheduleStorageReclaim()
            let claim = Claim(task)
            NotificationCenter.default.post(name: storageReclaimRequest, object: claim)
            DispatchQueue.main.asyncAfter(deadline: .now() + 25) {
                claim.take()?.setTaskCompleted(success: false)
            }
        }
    }

    /// Not tied to power or network: the pass only reads local state and skips
    /// anything iCloud has not finished uploading, so it is safe to run often.
    static func scheduleStorageReclaim(earliest: TimeInterval = 20 * 60) {
        let request = BGProcessingTaskRequest(identifier: storageReclaimIdentifier)
        request.requiresNetworkConnectivity = false
        request.requiresExternalPower = false
        request.earliestBeginDate = Date().addingTimeInterval(earliest)
        try? BGTaskScheduler.shared.submit(request)
    }
}

final class ContextAppDelegate: NSObject, UIApplicationDelegate {
    func application(
        _ application: UIApplication,
        didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil
    ) -> Bool {
        VaultPrivacyLog.installCrashHandlers()
        VaultPrivacyLog.event("app launch", category: "lifecycle")
        // Reattaches any background transfers that outlived the last launch.
        VaultBackgroundDownloader.shared.activate()
        ContextBackgroundMaintenance.register()
        ContextBackgroundMaintenance.scheduleStorageReclaim()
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
