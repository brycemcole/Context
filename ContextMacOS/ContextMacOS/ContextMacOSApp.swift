import SwiftUI

@main
struct ContextMacOSApp: App {
    @StateObject private var model = VaultMacViewModel()

    var body: some Scene {
        WindowGroup {
            ContentView(model: model)
                .frame(minWidth: 780, minHeight: 520)
        }
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Open Vault…") {
                    model.presentFolderChooser()
                }
                .keyboardShortcut("o", modifiers: .command)
            }
            CommandGroup(after: .sidebar) {
                Button("Lock") {
                    model.lock()
                }
                .disabled(!model.isUnlocked)
                .keyboardShortcut("l", modifiers: [.command, .shift])
            }
        }
    }
}
