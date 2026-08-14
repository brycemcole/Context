import Foundation

/// Controls when an unlocked session must be re-authenticated.
///
/// Context historically kept a session unlocked indefinitely once opened. The
/// duress PIN, hidden folders, and recovery codes all assume a session cannot
/// simply be picked up by whoever holds the phone, so the runtime posture is
/// brought in line with that threat model here.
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

    /// Default posture: re-authenticate after five minutes away and never
    /// interrupt an active foreground session such as a long reading run.
    static let defaultAutoLock = ContextAutoLockInterval.fiveMinutes
    static let defaultIdleLock = ContextAutoLockInterval.never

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
