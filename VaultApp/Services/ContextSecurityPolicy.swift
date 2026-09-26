import Foundation

/// Controls when an unlocked session must be re-authenticated.
///
/// The lock screen never appears on a regular launch or foreground return
/// unless an interval was explicitly chosen in Settings. Hidden content is
/// guarded separately and always: opening a hidden folder asks for Face ID,
/// and one that was open when the app backgrounded collapses after thirty
/// seconds away.
enum ContextAutoLockInterval: String, CaseIterable, Sendable, Identifiable {
    case immediately
    case oneMinute
    case fiveMinutes
    case fifteenMinutes
    case oneHour
    case never

    var id: String { rawValue }

    /// Seconds a backgrounded or idle session may survive. `nil` means never.
    var timeout: TimeInterval? {
        switch self {
        case .immediately: 0
        case .oneMinute: 60
        case .fiveMinutes: 5 * 60
        case .fifteenMinutes: 15 * 60
        case .oneHour: 60 * 60
        case .never: nil
        }
    }

    var title: String {
        switch self {
        case .immediately: "Immediately"
        case .oneMinute: "After 1 Minute"
        case .fiveMinutes: "After 5 Minutes"
        case .fifteenMinutes: "After 15 Minutes"
        case .oneHour: "After 1 Hour"
        case .never: "Never"
        }
    }
}

/// Pure decision logic for the session lock posture. `VaultViewModel` owns the
/// clock and published state so these rules stay testable without a scene.
enum ContextSecurityPolicy {
    static let autoLockDefaultsKey = "security.autoLockInterval"
    static let idleLockDefaultsKey = "security.idleLockInterval"
    static let screenshotWarningDefaultsKey = "security.warnOnScreenshot"
    static let concealInSwitcherDefaultsKey = "security.concealInSwitcher"
    static let faceIDOnLaunchDefaultsKey = "security.requireFaceIDOnLaunch"

    static let defaultAutoLock = ContextAutoLockInterval.never
    static let defaultIdleLock = ContextAutoLockInterval.never

    static func requiresFaceIDOnLaunch(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: faceIDOnLaunchDefaultsKey) as? Bool ?? false
    }

    static func interval(
        forKey key: String,
        fallback: ContextAutoLockInterval,
        defaults: UserDefaults = .standard
    ) -> ContextAutoLockInterval {
        guard let raw = defaults.string(forKey: key),
              let value = ContextAutoLockInterval(rawValue: raw) else { return fallback }
        return value
    }

    /// True when a session that went to the background at `backgroundedAt`
    /// must be re-authenticated upon returning at `now`.
    static func requiresReauthentication(
        backgroundedAt: Date?,
        now: Date,
        interval: ContextAutoLockInterval
    ) -> Bool {
        guard let backgroundedAt, let timeout = interval.timeout else { return false }
        return now.timeIntervalSince(backgroundedAt) >= timeout
    }

    /// True when a foreground session has been idle long enough to lock.
    /// Idle means no recorded user interaction, not merely elapsed time.
    static func requiresIdleReauthentication(
        lastInteractionAt: Date?,
        now: Date,
        interval: ContextAutoLockInterval
    ) -> Bool {
        guard let timeout = interval.timeout, timeout > 0 else { return false }
        guard let lastInteractionAt else { return false }
        return now.timeIntervalSince(lastInteractionAt) >= timeout
    }
}

/// How long trashed items are kept before Context reclaims their space.
///
/// Trash previously grew forever: nothing purged it, and every trashed entry
/// kept its full encrypted blob on disk. Retention is opt-out rather than
/// opt-in because unbounded growth is the surprising behavior, but `.forever`
/// preserves the old semantics exactly for anyone who wants them.
enum VaultTrashRetention: String, CaseIterable, Sendable, Identifiable {
    case sevenDays
    case thirtyDays
    case ninetyDays
    case forever

    static let defaultsKey = "storage.trashRetention"
    static let `default` = VaultTrashRetention.thirtyDays

    var id: String { rawValue }

    var days: Int? {
        switch self {
        case .sevenDays: 7
        case .thirtyDays: 30
        case .ninetyDays: 90
        case .forever: nil
        }
    }

    var title: String {
        switch self {
        case .sevenDays: "After 7 Days"
        case .thirtyDays: "After 30 Days"
        case .ninetyDays: "After 90 Days"
        case .forever: "Keep Forever"
        }
    }

    static func current(defaults: UserDefaults = .standard) -> VaultTrashRetention {
        guard let raw = defaults.string(forKey: defaultsKey),
              let value = VaultTrashRetention(rawValue: raw) else { return .default }
        return value
    }

    /// Entries whose retention window has elapsed.
    static func expiredEntryIDs(
        in entries: [VaultEntry],
        retention: VaultTrashRetention,
        now: Date = Date()
    ) -> Set<UUID> {
        guard let days = retention.days else { return [] }
        let cutoff = now.addingTimeInterval(-Double(days) * 24 * 60 * 60)
        return Set(
            entries
                .filter { entry in
                    guard let deletedAt = entry.deletedAt else { return false }
                    return deletedAt < cutoff
                }
                .map(\.id)
        )
    }
}

/// How long an encrypted body stays on this iPhone once a verified copy is
/// already in the cloud mirror.
///
/// iCloud was written to as a backup, so nothing ever removed the local
/// original: a vault that had fully uploaded still occupied its whole size on
/// device. This window is what makes the mirror load-bearing. Anything not
/// opened inside it is dropped locally and rehydrated the moment it is tapped,
/// so the library can be larger than the phone.
enum VaultCloudOffloadRetention: String, CaseIterable, Sendable, Identifiable {
    case immediately
    case sevenDays
    case thirtyDays
    case ninetyDays
    case never

    static let defaultsKey = "storage.cloudOffloadRetention"
    static let `default` = VaultCloudOffloadRetention.immediately

    var id: String { rawValue }

    var days: Int? {
        switch self {
        case .immediately: 0
        case .sevenDays: 7
        case .thirtyDays: 30
        case .ninetyDays: 90
        case .never: nil
        }
    }

    var title: String {
        switch self {
        case .immediately: "Immediately"
        case .sevenDays: "7 Days"
        case .thirtyDays: "30 Days"
        case .ninetyDays: "90 Days"
        case .never: "Forever"
        }
    }

    static func current(defaults: UserDefaults = .standard) -> VaultCloudOffloadRetention {
        guard let raw = defaults.string(forKey: defaultsKey),
              let value = VaultCloudOffloadRetention(rawValue: raw) else { return .default }
        return value
    }
}

/// Switch and thresholds for the local-storage reclaim layer. On by default,
/// because a vault larger than the phone is the whole point of storing in
/// iCloud; the pass only runs at all when iCloud is the chosen storage.
enum VaultCloudOffload {
    static let enabledDefaultsKey = "storage.cloudOffloadEnabled"

    static func isEnabled(defaults: UserDefaults = .standard) -> Bool {
        defaults.object(forKey: enabledDefaultsKey) as? Bool ?? true
    }

    /// Bodies the user pinned by hand — an explicit download, a favorite, an
    /// item still waiting on deferred compression — are never reclaimed.
    static func isExemptFromOffload(_ entry: VaultEntry) -> Bool {
        entry.favorite
            || entry.pinnedLocally == true
            || entry.pendingCompressionChoice != nil
            || entry.ephemeralDuplicate
            || entry.deletedAt != nil
    }
}

/// How much local storage the app may hold for non-pinned bodies before the
/// oldest ones are dropped in favor of the verified cloud copies. Pinned
/// bodies are the user's explicit choice and are never counted or removed.
enum VaultOffloadBudget: String, CaseIterable, Sendable, Identifiable {
    case oneGB
    case twoGB
    case fiveGB
    case unlimited

    static let defaultsKey = "storage.offloadBudget"
    static let `default` = VaultOffloadBudget.oneGB

    var id: String { rawValue }

    var byteCount: Int64? {
        switch self {
        case .oneGB: 1_000_000_000
        case .twoGB: 2_000_000_000
        case .fiveGB: 5_000_000_000
        case .unlimited: nil
        }
    }

    var title: String {
        switch self {
        case .oneGB: "1 GB"
        case .twoGB: "2 GB"
        case .fiveGB: "5 GB"
        case .unlimited: "Unlimited"
        }
    }

    static func current(defaults: UserDefaults = .standard) -> VaultOffloadBudget {
        guard let raw = defaults.string(forKey: defaultsKey),
              let value = VaultOffloadBudget(rawValue: raw) else { return .default }
        return value
    }
}
