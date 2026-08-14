import SwiftUI

/// Shared control geometry for Context.
///
/// Primary action controls use a 48-point interaction target. Compact navigation and
/// filter pills deliberately use their native intrinsic height instead.
enum VaultControlSizing {
    static let actionHeight: CGFloat = 48
    static let iconActionSize: CGFloat = 48
    static let compactActionLabelHeight: CGFloat = 32
    static let compactPillHorizontalPadding: CGFloat = 4
}

extension View {
    /// Sizes the content inside a compact icon action. Apply this to the icon,
    /// then apply `vaultIconActionTarget()` to its Button or Menu.
    func vaultIconActionLabel() -> some View {
        frame(
            width: VaultControlSizing.compactActionLabelHeight,
            height: VaultControlSizing.compactActionLabelHeight
        )
    }

    /// Preserves Context's 48 by 48-point icon-action interaction target.
    func vaultIconActionTarget() -> some View {
        frame(
            width: VaultControlSizing.iconActionSize,
            height: VaultControlSizing.iconActionSize
        )
        .contentShape(Rectangle())
    }

    /// Keeps a wider action at the same 48-point height as icon actions.
    func vaultWideActionTarget() -> some View {
        frame(
            maxWidth: .infinity,
            minHeight: VaultControlSizing.actionHeight,
            maxHeight: VaultControlSizing.actionHeight
        )
        .contentShape(Rectangle())
    }

    /// Labels navigation/filter chips without inflating them to action height.
    func vaultCompactPillLabel() -> some View {
        padding(.horizontal, VaultControlSizing.compactPillHorizontalPadding)
    }
}
