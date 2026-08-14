import AppIntents
import Foundation
import UniformTypeIdentifiers

/// Shortcuts, Siri, and Action button entry points.
///
/// Context previously had no automation surface at all beyond a single static
/// home-screen quick action, so capture always required opening the app and
/// driving the share sheet by hand.
///
/// Two deliberate constraints shape these intents:
///
/// 1. Capture intents write to the shared inbox rather than the vault. The
///    inbox is the same path the share extension uses, so an intent never
///    needs the vault unlocked and never holds encryption keys. Items are
///    ingested on the next launch exactly like a share.
/// 2. No intent reads vault contents. Returning file names or search results
///    to Shortcuts would let any automation exfiltrate an encrypted library
///    without authentication, which would undo the app's central guarantee.
///    Search intents therefore open the app at a query instead of answering.

/// Saves a link into Context without opening it.
struct SaveLinkToContextIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Link to Context"
    static let description = IntentDescription(
        "Saves a web address into Context's Input. It is encrypted the next time Context opens.",
        categoryName: "Capture"
    )
    static let openAppWhenRun = false

    @Parameter(title: "Link")
    var url: URL

    @Parameter(title: "Note", default: nil)
    var note: String?

    static var parameterSummary: some ParameterSummary {
        Summary("Save \(\.$url) to Context")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let payload = note.map { "\(url.absoluteString)\n\($0)" } ?? url.absoluteString
        guard let data = payload.data(using: .utf8) else {
            return .result(dialog: "That link could not be saved.")
        }
        try VaultShareInbox.save(
            data: data,
            originalName: url.absoluteString,
            contentTypeIdentifier: UTType.url.identifier,
            sourceURL: url.absoluteString,
            sourceApplication: "Shortcuts"
        )
        return .result(dialog: "Saved to Context.")
    }
}

/// Saves arbitrary files into Context.
struct SaveFilesToContextIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Files to Context"
    static let description = IntentDescription(
        "Saves one or more files into Context's Input. They are encrypted the next time Context opens.",
        categoryName: "Capture"
    )
    static let openAppWhenRun = false

    @Parameter(title: "Files", supportedTypeIdentifiers: ["public.data"])
    var files: [IntentFile]

    static var parameterSummary: some ParameterSummary {
        Summary("Save \(\.$files) to Context")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        var saved = 0
        for file in files {
            let data = try await file.data(contentType: file.type ?? .data)
            let name = file.filename
            let identifier = (file.type ?? .data).identifier
            do {
                try VaultShareInbox.save(
                    data: data,
                    originalName: name,
                    contentTypeIdentifier: identifier,
                    sourceApplication: "Shortcuts"
                )
                saved += 1
            } catch {
                continue
            }
        }
        guard saved > 0 else { return .result(dialog: "Nothing could be saved.") }
        return .result(dialog: "Saved \(saved) item\(saved == 1 ? "" : "s") to Context.")
    }
}

/// Saves typed or dictated text as a note.
struct SaveTextToContextIntent: AppIntent {
    static let title: LocalizedStringResource = "Save Text to Context"
    static let description = IntentDescription(
        "Saves a note into Context's Input, encrypted the next time Context opens.",
        categoryName: "Capture"
    )
    static let openAppWhenRun = false

    @Parameter(title: "Text", inputOptions: String.IntentInputOptions(multiline: true))
    var text: String

    static var parameterSummary: some ParameterSummary {
        Summary("Save \(\.$text) to Context")
    }

    func perform() async throws -> some IntentResult & ProvidesDialog {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, let data = trimmed.data(using: .utf8) else {
            return .result(dialog: "There was no text to save.")
        }
        let title = trimmed
            .prefix(40)
            .replacingOccurrences(of: "\n", with: " ")
            .trimmingCharacters(in: .whitespaces)
        try VaultShareInbox.save(
            data: data,
            originalName: "\(title.isEmpty ? "Note" : title).txt",
            contentTypeIdentifier: UTType.plainText.identifier,
            sourceApplication: "Shortcuts"
        )
        return .result(dialog: "Saved to Context.")
    }
}

/// Opens Context on its search field, pre-filled. Results are shown in the app
/// behind normal authentication rather than returned to the automation.
struct SearchContextIntent: AppIntent {
    static let title: LocalizedStringResource = "Search Context"
    static let description = IntentDescription(
        "Opens Context and searches your encrypted library. Results stay inside the app.",
        categoryName: "Search"
    )
    static let openAppWhenRun = true

    @Parameter(title: "Query")
    var query: String

    static var parameterSummary: some ParameterSummary {
        Summary("Search Context for \(\.$query)")
    }

    @MainActor
    func perform() async throws -> some IntentResult {
        ContextIntentRouter.shared.requestSearch(query)
        return .result()
    }
}

/// Opens the Input inbox, the no-sort landing area for new captures.
struct OpenContextInputIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Context Input"
    static let description = IntentDescription(
        "Opens Context's Input folder to review recently captured items.",
        categoryName: "Navigation"
    )
    static let openAppWhenRun = true

    @MainActor
    func perform() async throws -> some IntentResult {
        ContextIntentRouter.shared.requestOpenInput()
        return .result()
    }
}

/// Locks the current session immediately.
struct LockContextIntent: AppIntent {
    static let title: LocalizedStringResource = "Lock Context"
    static let description = IntentDescription(
        "Requires Face ID or your PIN the next time Context is opened.",
        categoryName: "Security"
    )
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        ContextIntentRouter.shared.requestLock()
        return .result(dialog: "Context locked.")
    }
}

/// Carries intent requests to whichever view model is live. Intents can run
/// before the scene exists, so requests are buffered until it attaches.
@MainActor
final class ContextIntentRouter {
    static let shared = ContextIntentRouter()

    enum Request: Equatable {
        case search(String)
        case openInput
        case lock
    }

    private(set) var pending: Request?
    private var handler: ((Request) -> Void)?

    func attach(_ handler: @escaping (Request) -> Void) {
        self.handler = handler
        if let pending {
            self.pending = nil
            handler(pending)
        }
    }

    func requestSearch(_ query: String) { deliver(.search(query)) }
    func requestOpenInput() { deliver(.openInput) }
    func requestLock() { deliver(.lock) }

    private func deliver(_ request: Request) {
        guard let handler else {
            pending = request
            return
        }
        handler(request)
    }
}

struct ContextShortcuts: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: SaveLinkToContextIntent(),
            phrases: ["Save this link to \(.applicationName)"],
            shortTitle: "Save Link",
            systemImageName: "link.badge.plus"
        )
        AppShortcut(
            intent: SaveTextToContextIntent(),
            phrases: ["Save a note to \(.applicationName)"],
            shortTitle: "Save Note",
            systemImageName: "square.and.pencil"
        )
        AppShortcut(
            intent: SearchContextIntent(),
            phrases: ["Search \(.applicationName)"],
            shortTitle: "Search",
            systemImageName: "magnifyingglass"
        )
        AppShortcut(
            intent: OpenContextInputIntent(),
            phrases: ["Open \(.applicationName) Input"],
            shortTitle: "Open Input",
            systemImageName: "tray.and.arrow.down"
        )
        AppShortcut(
            intent: LockContextIntent(),
            phrases: ["Lock \(.applicationName)"],
            shortTitle: "Lock",
            systemImageName: "lock.fill"
        )
    }
}
