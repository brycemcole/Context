# Context Control Style Guide

Context uses two intentionally different control heights. Do not make every glass control the same size.

## Action controls

- Icon-only actions have a **44 x 44 pt interaction target**.
- Wider text actions have a **44 pt interaction height**.
- Controls in the same action bar share the same 44 pt height.
- Keep the visible symbol or label compact inside that target. For glass icon buttons, use the 32 pt label box plus `.controlSize(.small)`, then preserve the 44 pt outer target.
- Destructive actions use the same geometry; color and role communicate destruction, not a larger size.
- System navigation and toolbar buttons stay native. SwiftUI supplies their platform hit behavior and layout.

Use the helpers in `VaultApp/DesignSystem/VaultControlSizing.swift`:

```swift
Button(action: action) {
    Image(systemName: "folder")
        .vaultIconActionLabel()
}
.buttonStyle(.glass)
.controlSize(.small)
.vaultIconActionTarget()

Button("Done", action: action)
    .buttonStyle(.glass)
    .controlSize(.small)
    .vaultWideActionTarget()
```

## Compact pills

- Folder, breadcrumb, navigation, filter, and scope pills use their **native compact pill height**.
- Do not apply the 44 pt action-height helper to a pill.
- Use `.vaultCompactPillLabel()` only for the small horizontal inset inside the native glass style.
- A pill can be wider than an action button without becoming taller.

```swift
Button(action: selectFolder) {
    Label("Input", systemImage: "folder")
        .vaultCompactPillLabel()
}
.buttonStyle(.glass)
```

## Review checklist

- Is this an action or a navigation/filter pill?
- Does every action in the row have a 44 pt interaction height?
- Do icon actions have a 44 x 44 pt target?
- Are pills still compact rather than forced to 44 pt?
- Does the native Button or Menu remain the interaction owner?
- Are accessibility labels and disabled/destructive states preserved?

