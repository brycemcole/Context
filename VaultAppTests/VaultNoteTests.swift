import XCTest
import UniformTypeIdentifiers
@testable import VaultApp

final class VaultNoteTests: XCTestCase {
    func testCardPreviewUsesReadableMarkdownAndMultipleLines() {
        XCTAssertEqual(
            VaultNoteService.cardPreview(from: "# Weekend\nVisit **Kyoto** and [the garden](https://example.com).\n- [ ] Bring `camera`"),
            "Weekend Visit Kyoto and the garden. Bring camera"
        )
        XCTAssertNil(VaultNoteService.cardPreview(from: " \n "))
        XCTAssertEqual(VaultNoteService.cardPreview(from: String(repeating: "a", count: 10_000))?.count, 320)
    }

    func testCardPreviewNeverIncludesEmbeddedImagePayload() {
        XCTAssertEqual(VaultNoteService.cardPreview(from: "![Photo](data:image/png;base64,AAAA) After the photo"), "Photo After the photo")
        let image = "![Photo](data:image/png;base64," + String(repeating: "A", count: 10_000) + ")"
        XCTAssertEqual(VaultNoteService.cardPreview(from: image), "Photo")
    }

    // MARK: Document round-trip

    func testNoteDocumentEncodesAndDecodesRoundTrip() throws {
        let created = Date(timeIntervalSince1970: 1_700_000_000)
        let document = VaultNoteService.makeDocument(
            title: "Recovery Scratchpad",
            body: "First line\n\nSecond line",
            createdAt: created
        )

        let data = try VaultNoteService.encode(document)
        let decoded = try JSONDecoder.noteDocument(from: data)

        XCTAssertEqual(decoded, document)
        XCTAssertEqual(decoded.version, VaultNoteService.documentVersion)
    }

    func testImportPayloadCarriesNoteIdentityAndDisplayMetadata() throws {
        let document = VaultNoteService.makeDocument(title: "Trip Ideas", body: "Kyoto in autumn")
        let payload = try VaultNoteService.makeImportPayload(from: document)

        XCTAssertEqual(payload.kind, .note)
        XCTAssertEqual(payload.contentType, .contextNote)
        XCTAssertEqual(payload.originalName, "Trip Ideas.\(VaultNoteService.fileExtension)")
        XCTAssertEqual(payload.displayTitle, "Trip Ideas")
        XCTAssertEqual(payload.displaySubtitle, "Kyoto in autumn")
    }

    func testUntitledNotesFallBackToRecognizableNames() throws {
        let document = VaultNoteService.makeDocument(title: "   ", body: "\nStill useful\n")
        let payload = try VaultNoteService.makeImportPayload(from: document)

        XCTAssertEqual(payload.originalName, "Note.\(VaultNoteService.fileExtension)")
        XCTAssertEqual(payload.displayTitle, "New Note")
        XCTAssertEqual(payload.displaySubtitle, "Still useful")
    }

    func testFileNamesStripPathUnsafeCharacters() throws {
        let document = VaultNoteService.makeDocument(
            title: "Server/Notes: \"budget\" \\2026",
            body: "body"
        )
        let payload = try VaultNoteService.makeImportPayload(from: document)

        XCTAssertFalse(payload.originalName.contains("/"))
        XCTAssertFalse(payload.originalName.contains(":"))
        XCTAssertFalse(payload.originalName.contains("\\"))
        XCTAssertTrue(payload.originalName.hasSuffix(".\(VaultNoteService.fileExtension)"))
    }

    func testSearchableTextOmitsEmptyBodies() {
        XCTAssertNil(VaultNoteService.searchableText(for: VaultNoteService.makeDocument(title: "Empty", body: "   \n ")))
        XCTAssertEqual(
            VaultNoteService.searchableText(for: VaultNoteService.makeDocument(title: "Full", body: "needle in haystack")),
            "needle in haystack"
        )
    }

    // MARK: Kind routing

    func testNoteContentTypesMapToNoteKind() {
        XCTAssertEqual(VaultStore.kind(for: .contextNote), .note)
        XCTAssertEqual(
            VaultStore.kind(for: .data, fileName: "scrawls.\(VaultNoteService.fileExtension)"),
            .note
        )
        XCTAssertEqual(VaultStore.kind(for: .contextNote, fileName: "ignored"), .note)
    }

    func testEntryRecognitionCoversLegacyAndCurrentShapes() {
        let byKind = VaultEntry(
            id: UUID(),
            originalName: "anything.bin",
            contentTypeIdentifier: UTType.data.identifier,
            importedAt: Date(),
            plainByteCount: 1,
            encryptedByteCount: 1,
            blobName: "a.vaultblob",
            kind: .note,
            folderID: nil,
            deletedAt: nil
        )
        let byContentType = VaultEntry(
            id: UUID(),
            originalName: "legacy.contextnote",
            contentTypeIdentifier: UTType.contextNote.identifier,
            importedAt: Date(),
            plainByteCount: 1,
            encryptedByteCount: 1,
            blobName: "b.vaultblob",
            kind: .document,
            folderID: nil,
            deletedAt: nil
        )
        let plainDocument = VaultEntry(
            id: UUID(),
            originalName: "real.pdf",
            contentTypeIdentifier: UTType.pdf.identifier,
            importedAt: Date(),
            plainByteCount: 1,
            encryptedByteCount: 1,
            blobName: "c.vaultblob",
            kind: .document,
            folderID: nil,
            deletedAt: nil
        )

        XCTAssertTrue(byKind.isSecureNote)
        XCTAssertTrue(byContentType.isSecureNote)
        XCTAssertFalse(plainDocument.isSecureNote)
    }

    func testSearchIndexKindTokenFindsNotes() {
        XCTAssertEqual(VaultSearchQuery.kind(for: "note"), .note)
        XCTAssertEqual(VaultSearchQuery.kind(for: "notes"), .note)
    }

    func testOCRSkipsNoteDocuments() {
        XCTAssertFalse(VaultOCRService.supports(.contextNote))
    }

    // MARK: Encrypted storage round-trip

    func testNotesImportDecryptAndEditPreservingIdentity() throws {
        let root = try temporaryDirectory(named: "NoteRoundTrip")
        defer { try? FileManager.default.removeItem(at: root) }
        var manifest = try VaultStore.createVault(in: root, passphrase: "123456")
        let key = try VaultStore.unlockVault(in: root, passphrase: "123456").1

        let document = VaultNoteService.makeDocument(title: "Seed Backups", body: "Print and bury.")
        manifest = try VaultStore.importPayloads(
            [try VaultNoteService.makeImportPayload(from: document)],
            folderURL: root,
            key: key,
            currentManifest: manifest
        )
        XCTAssertEqual(manifest.entries.count, 1)
        var entry = try XCTUnwrap(manifest.entries.first)
        XCTAssertEqual(entry.kind, .note)
        XCTAssertEqual(entry.linkTitle, "Seed Backups")

        let decryptedURL = try VaultStore.decryptedPreviewURL(for: entry, folderURL: root, key: key)
        XCTAssertEqual(try VaultNoteService.loadDocument(at: decryptedURL), document)

        let edited = VaultNoteService.makeDocument(
            title: "Seed Backups",
            body: "Print, bury, and verify yearly.",
            createdAt: document.createdAt
        )
        manifest = try VaultStore.replaceEntryData(
            entry,
            with: VaultNoteService.encode(edited),
            contentType: .contextNote,
            folderURL: root,
            key: key,
            currentManifest: manifest,
            preserveOriginalName: true
        )
        entry = try XCTUnwrap(manifest.entries.first(where: { $0.id == entry.id }))

        XCTAssertEqual(entry.originalName, "Seed Backups.\(VaultNoteService.fileExtension)")
        XCTAssertEqual(entry.kind, .note)
        XCTAssertEqual(entry.linkTitle, "Seed Backups")

        let editedURL = try VaultStore.decryptedPreviewURL(for: entry, folderURL: root, key: key)
        let reloaded = try VaultNoteService.loadDocument(at: editedURL)
        XCTAssertEqual(reloaded.body, "Print, bury, and verify yearly.")
        XCTAssertEqual(reloaded.createdAt, document.createdAt)
        XCTAssertNotEqual(VaultNoteService.searchableText(for: reloaded), VaultNoteService.searchableText(for: document))
    }

    private func temporaryDirectory(named name: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
}

private extension JSONDecoder {
    static func noteDocument(from data: Data) throws -> NoteDocument {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .secondsSince1970
        return try decoder.decode(NoteDocument.self, from: data)
    }
}
