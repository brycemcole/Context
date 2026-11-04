import ImageIO
import PhotosUI
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct SecureNoteEditorRequest: Identifiable, Hashable {
    let id = UUID()
    /// `nil` creates a brand-new note; otherwise the entry being edited.
    let entry: VaultEntry?
    let document: NoteDocument
    /// Raw `.md` files are edited as plain text and written back unchanged in format.
    var isMarkdownFile = false

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    func hash(into hasher: inout Hasher) { hasher.combine(id) }
}

enum NoteImageEncoder {
    static func markdownImage(from data: Data, maxPixelSize: Int = 1600) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let thumbnailOptions: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, thumbnailOptions as CFDictionary) else {
            return nil
        }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            output, UTType.jpeg.identifier as CFString, 1, nil
        ) else { return nil }
        let properties: [CFString: Any] = [kCGImageDestinationLossyCompressionQuality: 0.75]
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return "![image](data:image/jpeg;base64,\((output as Data).base64EncodedString()))"
    }
}

/// Create-and-edit surface for encrypted notes. Saving writes the note
/// document into the vault's encrypted blob storage; nothing about the note
/// ever leaves the device.
struct SecureNoteEditorView: View {
    private enum Mode { case read, edit }
    private enum Field: Hashable { case title, body }

    private enum ListMarker {
        case bullet, numbered, task, quote

        func marker(_ number: Int) -> String {
            switch self {
            case .bullet: return "- "
            case .numbered: return "\(number). "
            case .task: return "- [ ] "
            case .quote: return "> "
            }
        }

        func matches(_ line: String) -> Bool {
            switch self {
            case .bullet: return line.hasPrefix("- ")
            case .numbered: return Self.numberedPrefixLength(in: line) != nil
            case .task: return line.hasPrefix("- [ ] ") || line.hasPrefix("- [x] ")
            case .quote: return line.hasPrefix("> ")
            }
        }

        func stripped(_ line: String) -> String {
            switch self {
            case .bullet, .quote:
                return String(line.dropFirst(2))
            case .task:
                return String(line.dropFirst(6))
            case .numbered:
                guard let length = Self.numberedPrefixLength(in: line) else { return line }
                return String(line.dropFirst(length))
            }
        }

        static func numberedPrefixLength(in line: String) -> Int? {
            var digits = 0
            for character in line {
                if character.isASCII, character.isNumber {
                    digits += 1
                } else {
                    break
                }
            }
            guard digits > 0 else { return nil }
            let rest = line.dropFirst(digits)
            guard rest.hasPrefix(". ") else { return nil }
            return digits + 2
        }
    }

    private static let tableTemplate = "| Column | Column |\n| --- | --- |\n| Cell | Cell |\n| Cell | Cell |"

    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @FocusState private var focusedField: Field?
    @ObservedObject var model: VaultViewModel
    let request: SecureNoteEditorRequest

    @State private var mode: Mode
    @State private var title: String
    @State private var bodyText: String
    @State private var selection: TextSelection?
    @State private var searchText = ""
    @State private var matchIndex = 0
    @State private var updatedAt: Date
    @State private var isSaving = false
    @State private var isProcessingImage = false
    @State private var photoSelection: PhotosPickerItem?
    @State private var showingPhotoPicker = false
    @State private var showingDiscardConfirmation = false
    @State private var showingLinkPrompt = false
    @State private var showingImagePrompt = false
    @State private var linkURL = ""
    @State private var imageURL = ""
    @State private var errorText: String?
    @State private var saveCount = 0
    @State private var taskToggleCount = 0
    @State private var wordCount = 0

    private var isNewNote: Bool { request.entry == nil }

    init(model: VaultViewModel, request: SecureNoteEditorRequest) {
        self.model = model
        self.request = request
        _mode = State(initialValue: request.entry == nil ? .edit : .read)
        _title = State(initialValue: request.document.title)
        _bodyText = State(initialValue: request.document.body)
        _updatedAt = State(initialValue: request.document.updatedAt)
        _wordCount = State(initialValue: Self.countWords(request.document.body))
    }

    private var isDirty: Bool {
        title != request.document.title || bodyText != request.document.body
    }

    private var hasContent: Bool {
        !title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !bodyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    private var canSave: Bool {
        !isSaving && !isProcessingImage && isDirty && hasContent
    }

    private var displayTitle: String {
        let trimmed = title.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? fallbackTitle : trimmed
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

    private static func countWords(_ text: String) -> Int {
        VaultNoteService.removingEmbeddedImageData(from: text)
            .split(whereSeparator: \.isWhitespace)
            .count
    }

    private var markdownExport: String {
        request.isMarkdownFile ? bodyText : "# \(displayTitle)\n\n\(bodyText)"
    }

    private var errorPresented: Binding<Bool> {
        Binding(
            get: { errorText != nil },
            set: { if !$0 { errorText = nil } }
        )
    }

    var body: some View {
        Group {
            Group {
                if mode == .read {
                    readContent.transition(.opacity)
                } else {
                    editContent.transition(.opacity)
                }
            }
            .navigationTitle(mode == .read ? "" : (isNewNote ? "New Note" : (request.isMarkdownFile ? displayTitle : "Edit Note")))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { toolbarContent }
            .photosPicker(isPresented: $showingPhotoPicker, selection: $photoSelection, matching: .images)
            .onChange(of: photoSelection) { _, item in
                guard let item else { return }
                photoSelection = nil
                Task { await insertPhoto(item) }
            }
            .overlay {
                if isProcessingImage {
                    ProgressView("Preparing photo…")
                        .padding(.horizontal, 20)
                        .padding(.vertical, 14)
                        .glassEffect(.regular, in: .rect(cornerRadius: 16))
                        .transition(.opacity)
                }
            }
            .alert("Insert Link", isPresented: $showingLinkPrompt) {
                TextField("https://", text: $linkURL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Insert") { insertLink() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Enter the address this text should link to.")
            }
            .alert("Insert Image from URL", isPresented: $showingImagePrompt) {
                TextField("https://", text: $imageURL)
                    .textContentType(.URL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button("Insert") { insertImageFromURL() }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("Enter the address of an image to embed in the note.")
            }
            .alert("Couldn’t Complete That", isPresented: errorPresented) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorText ?? "")
            }
            .confirmationDialog("Discard changes?", isPresented: $showingDiscardConfirmation, titleVisibility: .visible) {
                Button("Discard Changes", role: .destructive) { dismiss() }
                Button("Keep Editing", role: .cancel) {}
            } message: {
                Text("Your edits to this note have not been saved.")
            }
        }
        .scrollEdgeEffectStyle(.soft, for: .all)
        .navigationBarBackButtonHidden(isDirty || isSaving)
        .sensoryFeedback(.success, trigger: saveCount)
        .sensoryFeedback(.selection, trigger: taskToggleCount)
        .onAppear {
            if isNewNote { focusedField = .title }
        }
        .onChange(of: mode) { _, newMode in
            if newMode == .read { wordCount = Self.countWords(bodyText) }
            if newMode == .edit, !isNewNote { focusedField = .body }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        if isDirty || isSaving {
            ToolbarItem(placement: .topBarLeading) {
                Button { requestClose() } label: {
                    Image(systemName: "chevron.backward")
                }
                .disabled(isSaving)
                .accessibilityLabel("Back")
            }
        }
        if mode == .read {
            ToolbarItem(placement: .primaryAction) {
                Menu {
                    ShareLink(item: markdownExport, subject: Text(displayTitle)) {
                        Label("Share Markdown", systemImage: "square.and.arrow.up")
                    }
                    Button {
                        UIPasteboard.general.string = markdownExport
                    } label: {
                        Label("Copy Markdown", systemImage: "doc.on.doc")
                    }
                } label: {
                    Image(systemName: "ellipsis")
                }
                .accessibilityLabel("More")
            }
        }
        ToolbarItem(placement: .primaryAction) {
            Button { toggleMode() } label: {
                Image(systemName: mode == .read ? "square.and.pencil" : "eye")
            }
            .accessibilityLabel(mode == .read ? "Edit" : "Preview")
        }
        if canSave || isSaving {
            ToolbarItem(placement: .confirmationAction) {
                Button { Task { await save() } } label: {
                    if isSaving {
                        ProgressView()
                    } else {
                        Image(systemName: "checkmark")
                    }
                }
                .buttonStyle(.glassProminent)
                .disabled(isSaving)
                .accessibilityLabel("Save")
            }
        }
    }

    private var activeSearchQuery: String {
        searchText.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var readContent: some View {
        let matches = MarkdownSearch.matchBlocks(
            in: MarkdownDocumentCache.blocks(for: bodyText),
            query: activeSearchQuery
        )
        let current = matches.isEmpty ? 0 : min(matchIndex, matches.count - 1)
        return ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if !request.isMarkdownFile {
                        Text(displayTitle)
                            .font(.largeTitle.bold())
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Group {
                        if isDirty {
                            Text("Unsaved changes · \(wordCount) words")
                        } else {
                            Text("Edited \(Text(updatedAt, style: .relative)) · \(wordCount) words")
                        }
                    }
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    if bodyText.isEmpty {
                        Text("Nothing written yet. Tap the pencil to start.")
                            .foregroundStyle(.secondary)
                    } else {
                        MarkdownView(bodyText, onToggleTask: { toggleTask(at: $0) })
                            .environment(\.markdownSearchQuery, activeSearchQuery)
                    }
                }
                .frame(maxWidth: 680, alignment: .leading)
                .frame(maxWidth: .infinity)
                .padding(.horizontal, 20)
                .padding(.vertical, 12)
            }
            .searchable(text: $searchText, placement: .navigationBarDrawer(displayMode: .automatic), prompt: "Search note")
            .safeAreaInset(edge: .bottom) {
                if !activeSearchQuery.isEmpty {
                    matchNavigator(count: matches.count, current: current)
                }
            }
            .onChange(of: searchText) { _, _ in
                matchIndex = 0
                scrollToMatch(matches, current: 0, proxy: proxy)
            }
            .onChange(of: matchIndex) { _, _ in
                scrollToMatch(matches, current: current, proxy: proxy)
            }
        }
    }

    private func matchNavigator(count: Int, current: Int) -> some View {
        HStack(spacing: 14) {
            Button { stepMatch(-1, count: count, current: current) } label: {
                Image(systemName: "chevron.up")
            }
            .disabled(count == 0)
            .accessibilityLabel("Previous match")
            Text(count == 0 ? "No matches" : "\(current + 1) of \(count)")
                .font(.footnote.monospacedDigit())
                .foregroundStyle(.secondary)
                .frame(minWidth: 84)
            Button { stepMatch(1, count: count, current: current) } label: {
                Image(systemName: "chevron.down")
            }
            .disabled(count == 0)
            .accessibilityLabel("Next match")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .glassEffect(.regular, in: .capsule)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity)
    }

    private func stepMatch(_ delta: Int, count: Int, current: Int) {
        guard count > 0 else { return }
        matchIndex = (current + delta + count) % count
    }

    private func scrollToMatch(_ matches: [Int], current: Int, proxy: ScrollViewProxy) {
        guard matches.indices.contains(current) else { return }
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.25)) {
            proxy.scrollTo(matches[current], anchor: .center)
        }
    }

    private var editContent: some View {
        VStack(alignment: .leading, spacing: 4) {
            if !request.isMarkdownFile {
            TextField("Title", text: $title, axis: .vertical)
                .font(.largeTitle.bold())
                .lineLimit(1...3)
                .textInputAutocapitalization(.sentences)
                .submitLabel(.next)
                .focused($focusedField, equals: .title)
                .onSubmit { focusedField = .body }
                .padding(.horizontal, 20)
                .padding(.top, 8)
            }
            TextEditor(text: $bodyText, selection: $selection)
                .font(.system(.body, design: .monospaced))
                .scrollContentBackground(.hidden)
                .focused($focusedField, equals: .body)
                .padding(.horizontal, 16)
        }
        .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: focusedField)
        .safeAreaInset(edge: .bottom) {
            if focusedField == .body {
                formattingBar
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
    }

    private var formattingBar: some View {
        ScrollView(.horizontal) {
            GlassEffectContainer(spacing: 8) {
                HStack(spacing: 8) {
                    formatButton("Heading", systemImage: "number") { cycleHeading() }
                    formatButton("Bold", systemImage: "bold") {
                        wrapSelection(prefix: "**", suffix: "**", placeholder: "bold")
                    }
                    formatButton("Italic", systemImage: "italic") {
                        wrapSelection(prefix: "*", suffix: "*", placeholder: "italic")
                    }
                    formatButton("Strikethrough", systemImage: "strikethrough") {
                        wrapSelection(prefix: "~~", suffix: "~~", placeholder: "text")
                    }
                    formatButton("Inline code", systemImage: "chevron.left.forwardslash.chevron.right") {
                        wrapSelection(prefix: "`", suffix: "`", placeholder: "code")
                    }
                    formatButton("Code block", systemImage: "curlybraces") {
                        insertBlock("```\ncode\n```", selecting: "code")
                    }
                    formatButton("Bullet list", systemImage: "list.bullet") { applyListMarker(.bullet) }
                    formatButton("Numbered list", systemImage: "list.number") { applyListMarker(.numbered) }
                    formatButton("Task", systemImage: "checklist") { applyListMarker(.task) }
                    formatButton("Quote", systemImage: "text.quote") { applyListMarker(.quote) }
                    formatButton("Link", systemImage: "link") {
                        linkURL = ""
                        showingLinkPrompt = true
                    }
                    formatButton("Table", systemImage: "tablecells") {
                        insertBlock(Self.tableTemplate, selecting: "Column")
                    }
                    formatButton("Divider", systemImage: "minus") { insertBlock("---") }
                    formatButton("Photo", systemImage: "photo") { showingPhotoPicker = true }
                    formatButton("Image from URL", systemImage: "photo.badge.plus") {
                        imageURL = ""
                        showingImagePrompt = true
                    }
                }
                .padding(.horizontal, 16)
            }
        }
        .scrollIndicators(.hidden)
        .padding(.vertical, 8)
    }

    private func formatButton(_ label: String, systemImage: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 16, weight: .medium))
                .frame(width: 36, height: 36)
        }
        .buttonStyle(.glass)
        .accessibilityLabel(label)
    }

    private func toggleMode() {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.22)) {
            mode = mode == .read ? .edit : .read
        }
    }

    private func requestClose() {
        if isDirty && !isSaving {
            showingDiscardConfirmation = true
        } else {
            dismiss()
        }
    }

    private func save() async {
        guard canSave else { return }
        isSaving = true
        defer { isSaving = false }
        let document = VaultNoteService.makeDocument(
            title: displayTitle,
            body: bodyText,
            createdAt: request.document.createdAt
        )
        let saved: Bool
        if request.isMarkdownFile, let entry = request.entry {
            saved = await model.saveMarkdownFile(bodyText, for: entry)
        } else if let entry = request.entry {
            saved = await model.saveNoteDocument(document, for: entry)
        } else {
            guard let payload = try? VaultNoteService.makeImportPayload(from: document) else {
                errorText = "The note could not be prepared for encryption."
                return
            }
            saved = await model.importPayloads([payload])
        }
        if saved {
            saveCount += 1
            dismiss()
        } else {
            errorText = "The note could not be saved to the vault."
        }
    }

    private func insertPhoto(_ item: PhotosPickerItem) async {
        isProcessingImage = true
        defer { isProcessingImage = false }
        guard let data = try? await item.loadTransferable(type: Data.self) else {
            errorText = "The photo could not be read."
            return
        }
        let markdown = await Task.detached(priority: .userInitiated) {
            NoteImageEncoder.markdownImage(from: data)
        }.value
        guard let markdown else {
            errorText = "The photo could not be converted for the note."
            return
        }
        insertImage(markdown: markdown)
    }

    private func insertImageFromURL() {
        let trimmed = imageURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isWebAddress(trimmed) else {
            errorText = "Enter a full web address that starts with https://."
            return
        }
        insertImage(markdown: "![image](\(trimmed))")
    }

    private func insertImage(markdown: String) {
        guard bodyText.count + markdown.count + 2 <= VaultNoteService.maximumBodyCharacters else {
            errorText = "This image would push the note past its size limit. Try a smaller photo or a web address instead."
            return
        }
        insertBlock(markdown)
    }

    private func insertLink() {
        let trimmed = linkURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard Self.isWebAddress(trimmed) else {
            errorText = "Enter a full web address that starts with https://."
            return
        }
        let range = currentSelectionRange()
        let selected = String(bodyText[range])
        let label = selected.isEmpty ? "link" : selected
        replaceSelection(range, with: "[\(label)](\(trimmed))", selectedOffsets: 1..<(1 + label.count))
    }

    private static func isWebAddress(_ value: String) -> Bool {
        guard !value.isEmpty, !value.contains(where: { $0.isWhitespace || $0 == ")" }),
              let url = URL(string: value),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              url.host != nil
        else { return false }
        return true
    }

    private func currentSelectionRange() -> Range<String.Index> {
        let end = bodyText.endIndex
        switch selection?.indices {
        case .selection(let range)?:
            return range
        case .multiSelection(let set)?:
            return set.ranges.first ?? end..<end
        default:
            return end..<end
        }
    }

    private func replaceSelection(
        _ range: Range<String.Index>,
        with replacement: String,
        selectedOffsets: Range<Int>? = nil
    ) {
        let base = bodyText.distance(from: bodyText.startIndex, to: range.lowerBound)
        bodyText.replaceSubrange(range, with: replacement)
        let start = bodyText.index(bodyText.startIndex, offsetBy: base)
        if let selectedOffsets {
            let lower = bodyText.index(start, offsetBy: selectedOffsets.lowerBound)
            let upper = bodyText.index(start, offsetBy: selectedOffsets.upperBound)
            selection = TextSelection(range: lower..<upper)
        } else {
            selection = TextSelection(insertionPoint: bodyText.index(start, offsetBy: replacement.count))
        }
    }

    private func wrapSelection(prefix: String, suffix: String, placeholder: String) {
        let range = currentSelectionRange()
        let selected = String(bodyText[range])
        let inner = selected.isEmpty ? placeholder : selected
        replaceSelection(
            range,
            with: prefix + inner + suffix,
            selectedOffsets: prefix.count..<(prefix.count + inner.count)
        )
    }

    private func insertBlock(_ block: String, selecting placeholder: String? = nil) {
        let range = currentSelectionRange()
        let atLineStart = range.lowerBound == bodyText.startIndex
            || bodyText[bodyText.index(before: range.lowerBound)] == "\n"
        let lead = atLineStart ? "" : "\n"
        var offsets: Range<Int>?
        if let placeholder, let found = block.range(of: placeholder) {
            let lower = lead.count + block.distance(from: block.startIndex, to: found.lowerBound)
            offsets = lower..<(lower + placeholder.count)
        }
        replaceSelection(range, with: lead + block + "\n", selectedOffsets: offsets)
    }

    private func lineStart(before index: String.Index) -> String.Index {
        guard let newline = bodyText[..<index].lastIndex(of: "\n") else { return bodyText.startIndex }
        return bodyText.index(after: newline)
    }

    private func transformLines(_ transform: ([String]) -> [String]) {
        let range = currentSelectionRange()
        let start = lineStart(before: range.lowerBound)
        let end = bodyText[range.upperBound...].firstIndex(of: "\n") ?? bodyText.endIndex
        let lines = bodyText[start..<end].components(separatedBy: "\n")
        let block = transform(lines).joined(separator: "\n")
        let base = bodyText.distance(from: bodyText.startIndex, to: start)
        bodyText.replaceSubrange(start..<end, with: block)
        let newStart = bodyText.index(bodyText.startIndex, offsetBy: base)
        selection = TextSelection(range: newStart..<bodyText.index(newStart, offsetBy: block.count))
    }

    private func applyListMarker(_ marker: ListMarker) {
        transformLines { lines in
            let content = lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            let shouldRemove = !content.isEmpty && content.allSatisfy { marker.matches($0) }
            var number = 0
            return lines.map { line in
                guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { return line }
                if shouldRemove { return marker.stripped(line) }
                number += 1
                return marker.marker(number) + line
            }
        }
    }

    private func cycleHeading() {
        transformLines { lines in
            guard let first = lines.first else { return lines }
            var result = lines
            result[0] = Self.nextHeading(first)
            return result
        }
    }

    private static func nextHeading(_ line: String) -> String {
        let hashes = line.prefix(while: { $0 == "#" }).count
        let level = (1...3).contains(hashes) && line.dropFirst(hashes).first == " " ? hashes : 0
        let next = level >= 3 ? 0 : level + 1
        let content = level > 0 ? String(line.dropFirst(level + 1)) : line
        return (next > 0 ? String(repeating: "#", count: next) + " " : "") + content
    }

    private func toggleTask(at index: Int) {
        var lines = bodyText.components(separatedBy: "\n")
        guard lines.indices.contains(index) else { return }
        let updated = Self.toggledTaskLine(lines[index])
        guard updated != lines[index] else { return }
        lines[index] = updated
        bodyText = lines.joined(separator: "\n")
        taskToggleCount += 1
    }

    private static func toggledTaskLine(_ line: String) -> String {
        guard let match = line.prefixMatch(of: /(\s*[-*+] \[)([ xX])\]/) else { return line }
        let wasUnchecked = match.output.2 == " "
        return String(match.output.1) + (wasUnchecked ? "x" : " ") + "]" + String(line[match.range.upperBound...])
    }
}
