import SwiftUI

struct SecureNoteEditorRequest: Identifiable {
    let id = UUID()
    /// `nil` creates a brand-new note; otherwise the entry being edited.
    let entry: VaultEntry?
    let document: NoteDocument
}

/// Create-and-edit surface for encrypted notes. Saving writes the note
/// document into the vault's encrypted blob storage; nothing about the note
/// ever leaves the device.
struct SecureNoteEditorView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel
    let request: SecureNoteEditorRequest

    @State private var title: String
    @State private var bodyText: String
    @State private var isSaving = false

    private var isNewNote: Bool { request.entry == nil }

    init(model: VaultViewModel, request: SecureNoteEditorRequest) {
        self.model = model
        self.request = request
        _title = State(initialValue: request.document.title)
        _bodyText = State(initialValue: request.document.body)
    }

    private var canSave: Bool {
        !isSaving && !(title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("Title", text: $title)
                        .textInputAutocapitalization(.sentences)
                }
                Section {
                    TextField("Start writing…", text: $bodyText, axis: .vertical)
                        .textInputAutocapitalization(.sentences)
                        .lineLimit(14...)
                } footer: {
                    Text("Notes are encrypted into this vault with the same AES-GCM protection as every other item. The body is searchable from the encrypted index.")
                }
            }
            .navigationTitle(isNewNote ? "New Note" : "Edit Note")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") { Task { await save() } }
                        .disabled(!canSave)
                }
            }
        }
        .interactiveDismissDisabled(isSaving)
    }

    private func save() async {
        isSaving = true
        defer { isSaving = false }
        let trimmedExistingTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let document = VaultNoteService.makeDocument(
            title: trimmedExistingTitle.isEmpty ? fallbackTitle : trimmedExistingTitle,
            body: bodyText,
            createdAt: request.document.createdAt
        )
        if let entry = request.entry {
            let saved = await model.saveNoteDocument(document, for: entry)
            if saved { dismiss() }
        } else {
            guard let payload = try? VaultNoteService.makeImportPayload(from: document) else {
                model.errorMessage = "The note could not be prepared for encryption."
                return
            }
            let imported = await model.importPayloads([payload])
            if imported { dismiss() }
        }
    }

    /// Untitled notes still need a filename base; derive one from the opening
    /// line so the vault listing stays recognizable.
    private var fallbackTitle: String {
        let firstLine = VaultNoteService.displayPreview(for: NoteDocument(
            version: VaultNoteService.documentVersion,
            title: "",
            body: bodyText,
            createdAt: request.document.createdAt,
            updatedAt: request.document.createdAt
        ))
        return firstLine ?? "New Note"
    }
}
