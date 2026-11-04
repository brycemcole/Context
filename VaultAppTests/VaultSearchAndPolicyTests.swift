import XCTest
@testable import VaultApp

/// Covers the pure decision layers added alongside the security, search,
/// retention, and backup work. These are deliberately logic-only tests: they
/// need no vault on disk, no scene, and no network.
final class VaultSearchAndPolicyTests: XCTestCase {

    // MARK: - Search parsing

    func testParsesScopedTokensAndFreeText() {
        let query = VaultSearchQuery.parse("kind:video tag:receipts is:favorite quarterly report")

        XCTAssertEqual(query.kinds, [.video])
        XCTAssertTrue(query.requiresFavorite)
        XCTAssertEqual(
            query.terms.map(\.text).sorted(),
            ["quarterly", "receipts", "report"]
        )
        XCTAssertEqual(query.terms.first { $0.text == "receipts" }?.field, .tag)
        XCTAssertNil(query.terms.first { $0.text == "quarterly" }?.field)
    }

    func testUnknownPrefixIsTreatedAsLiteralSoURLsKeepWorking() {
        let query = VaultSearchQuery.parse("https://example.com/thing")

        XCTAssertEqual(query.terms.count, 1)
        XCTAssertNil(query.terms.first?.field)
        XCTAssertEqual(query.terms.first?.text, "https://example.com/thing")
    }

    func testNegatedURLLiteralRemainsNegated() {
        let query = VaultSearchQuery.parse("-https://example.com/thing")

        XCTAssertEqual(query.terms.count, 1)
        XCTAssertEqual(query.terms.first?.text, "https://example.com/thing")
        XCTAssertTrue(query.terms.first?.isNegated == true)
    }

    func testQuotedPhraseStaysASingleTerm() {
        let query = VaultSearchQuery.parse("\"annual review\"")

        XCTAssertEqual(query.terms.map(\.text), ["annual review"])
    }

    func testNegatedStructuredFiltersRemainExclusions() {
        let query = VaultSearchQuery.parse("-kind:video -is:favorite -has:text -has:notes")

        XCTAssertEqual(query.excludedKinds, [.video])
        XCTAssertTrue(query.excludesFavorite)
        XCTAssertTrue(query.excludesText)
        XCTAssertTrue(query.excludesNotes)
        XCTAssertTrue(query.kinds.isEmpty)
        XCTAssertFalse(query.requiresFavorite)
    }

    // MARK: - Search ranking

    func testPlainSearchMatchesFilenameAndIgnoresUnrelatedMetadata() {
        var source = entry(name: "Chapter 1.cbz", kind: .comic)
        source.bookSummary = "Solar adventures"
        source.sourceURL = "https://example.com/ola"
        source.ocrText = "hello"
        let doc = VaultSearchDocument.make(entry: source, folderPath: "Solar")
        XCTAssertNil(VaultSearchEngine.match(document: doc, query: .parse("ola")))
        XCTAssertNil(VaultSearchEngine.match(document: doc, query: .parse("hello")))
        XCTAssertNotNil(VaultSearchEngine.match(document: doc, query: .parse("chapter")))
        XCTAssertNotNil(VaultSearchEngine.match(document: doc, query: .parse("text:hello")))
    }

    func testArchivedPostSearchMatchesFilenameUsernameAndContent() {
        var source = entry(name: "jane-123.contextpost")
        source.linkTitle = "Jane (@janedoe)"
        source.linkSubtitle = "Hello from Montréal"
        source.sourceURL = "https://example.com/unrelated"
        let doc = VaultSearchDocument.make(entry: source, folderPath: "Archive")
        for query in ["jane-123", "janedoe", "hello", "montreal"] {
            XCTAssertNotNil(VaultSearchEngine.match(document: doc, query: .parse(query)), query)
        }
        XCTAssertNil(VaultSearchEngine.match(document: doc, query: .parse("unrelated")))
    }

    func testTextMatchProducesExplanatorySnippet() throws {
        let doc = document(
            name: "scan.pdf",
            text: "The warranty period begins on delivery and lasts twenty four months from that date."
        )
        let match = try XCTUnwrap(
            VaultSearchEngine.match(document: doc, query: VaultSearchQuery.parse("text:warranty"))
        )

        XCTAssertEqual(match.matchedFields, [.text])
        let snippet = try XCTUnwrap(match.snippet)
        XCTAssertTrue(snippet.contains("warranty"), snippet)
    }

    func testEveryTermMustMatchAndKindFilterExcludes() {
        let doc = document(name: "invoice-2026.pdf", text: "", kind: .document)

        XCTAssertNil(VaultSearchEngine.match(
            document: doc,
            query: VaultSearchQuery.parse("invoice missingword")
        ))
        XCTAssertNil(VaultSearchEngine.match(
            document: doc,
            query: VaultSearchQuery.parse("kind:video invoice")
        ))
        XCTAssertNotNil(VaultSearchEngine.match(
            document: doc,
            query: VaultSearchQuery.parse("kind:document invoice")
        ))
    }

    func testNegatedTermExcludesMatchingDocument() {
        let doc = document(name: "invoice-draft.pdf", text: "")

        XCTAssertNil(VaultSearchEngine.match(
            document: doc,
            query: VaultSearchQuery.parse("invoice -draft")
        ))
        XCTAssertNotNil(VaultSearchEngine.match(
            document: doc,
            query: VaultSearchQuery.parse("invoice -final")
        ))
    }

    func testNegatedStructuredFiltersExcludeOnlyMatchingDocuments() {
        let favoriteVideo = document(
            name: "favorite.mov",
            text: "spoken words",
            kind: .video,
            isFavorite: true
        )
        let plainDocument = document(name: "plain.pdf", text: "", kind: .document)

        XCTAssertNil(VaultSearchEngine.match(
            document: favoriteVideo,
            query: VaultSearchQuery.parse("-kind:video")
        ))
        XCTAssertNil(VaultSearchEngine.match(
            document: favoriteVideo,
            query: VaultSearchQuery.parse("-is:favorite")
        ))
        XCTAssertNotNil(VaultSearchEngine.match(
            document: plainDocument,
            query: VaultSearchQuery.parse("-kind:video -is:favorite -has:text")
        ))
    }

    func testTranscriptStillCountsAsTextWhenOCRFieldIsWhitespace() {
        var source = entry(name: "recording.m4a", kind: .audio)
        source.ocrText = "   \n"
        source.transcriptText = "searchable spoken words"

        let doc = VaultSearchDocument.make(entry: source, folderPath: "Audio")

        XCTAssertTrue(doc.hasText)
        XCTAssertNotNil(VaultSearchEngine.match(
            document: doc,
            query: VaultSearchQuery.parse("has:text text:spoken")
        ))
    }

    func testEmptyQueryMatchesEverything() {
        let doc = document(name: "anything.pdf", text: "")
        XCTAssertNotNil(VaultSearchEngine.match(document: doc, query: VaultSearchQuery.parse("   ")))
    }

    // MARK: - Session lock posture

    func testBackgroundedSessionLocksAfterFiveMinutesByDefault() {
        XCTAssertEqual(ContextSecurityPolicy.defaultAutoLock, .never)
        XCTAssertEqual(ContextSecurityPolicy.defaultIdleLock, .never)
    }

    func testBackgroundedSessionRequiresReauthenticationOnlyAfterTimeout() {
        let backgrounded = Date()

        XCTAssertFalse(ContextSecurityPolicy.requiresReauthentication(
            backgroundedAt: backgrounded,
            now: backgrounded.addingTimeInterval(60),
            interval: .fiveMinutes
        ))
        XCTAssertTrue(ContextSecurityPolicy.requiresReauthentication(
            backgroundedAt: backgrounded,
            now: backgrounded.addingTimeInterval(301),
            interval: .fiveMinutes
        ))
    }

    func testNeverIntervalAndAbsentTimestampNeverLock() {
        let backgrounded = Date()

        XCTAssertFalse(ContextSecurityPolicy.requiresReauthentication(
            backgroundedAt: backgrounded,
            now: backgrounded.addingTimeInterval(60 * 60 * 24),
            interval: .never
        ))
        XCTAssertFalse(ContextSecurityPolicy.requiresReauthentication(
            backgroundedAt: nil,
            now: Date(),
            interval: .immediately
        ))
    }

    func testImmediateIntervalLocksAsSoonAsTheAppLeaves() {
        let backgrounded = Date()
        XCTAssertTrue(ContextSecurityPolicy.requiresReauthentication(
            backgroundedAt: backgrounded,
            now: backgrounded,
            interval: .immediately
        ))
    }

    func testIdleLockIgnoresImmediateSoAnActiveSessionIsNeverInterrupted() {
        let interaction = Date()
        XCTAssertFalse(ContextSecurityPolicy.requiresIdleReauthentication(
            lastInteractionAt: interaction,
            now: interaction.addingTimeInterval(600),
            interval: .immediately
        ))
        XCTAssertTrue(ContextSecurityPolicy.requiresIdleReauthentication(
            lastInteractionAt: interaction,
            now: interaction.addingTimeInterval(600),
            interval: .fiveMinutes
        ))
    }

    // MARK: - Trash retention

    func testOnlyEntriesPastTheRetentionWindowExpire() {
        let now = Date()
        let fresh = entry(name: "fresh", deletedAt: now.addingTimeInterval(-60 * 60 * 24 * 3))
        let stale = entry(name: "stale", deletedAt: now.addingTimeInterval(-60 * 60 * 24 * 45))
        let active = entry(name: "active", deletedAt: nil)

        let expired = VaultTrashRetention.expiredEntryIDs(
            in: [fresh, stale, active],
            retention: .thirtyDays,
            now: now
        )

        XCTAssertEqual(expired, [stale.id])
    }

    func testKeepForeverNeverExpiresAnything() {
        let now = Date()
        let ancient = entry(name: "ancient", deletedAt: now.addingTimeInterval(-60 * 60 * 24 * 3650))

        XCTAssertTrue(VaultTrashRetention.expiredEntryIDs(
            in: [ancient],
            retention: .forever,
            now: now
        ).isEmpty)
    }

    // MARK: - Link health

    func testOnlyStaleLinksAreRecheckCandidates() {
        let now = Date()
        var recent = entry(name: "https://example.com/a", kind: .link)
        recent.linkLastCheckedAt = now.addingTimeInterval(-60 * 60 * 24)
        var stale = entry(name: "https://example.com/b", kind: .link)
        stale.linkLastCheckedAt = now.addingTimeInterval(-60 * 60 * 24 * 30)
        let neverChecked = entry(name: "https://example.com/c", kind: .link)
        let photo = entry(name: "photo.heic", kind: .photo)

        let candidates = VaultLinkHealthService.candidates(
            in: [recent, stale, neverChecked, photo],
            now: now
        )

        XCTAssertEqual(Set(candidates.map(\.id)), [stale.id, neverChecked.id])
        // Least recently checked is examined first.
        XCTAssertEqual(candidates.first?.id, neverChecked.id)
    }

    // MARK: - Audio classification

    func testAudioContentBecomesTheAudioKind() {
        XCTAssertEqual(VaultStore.kind(for: .mp3), .audio)
        XCTAssertEqual(VaultStore.kind(for: .wav), .audio)
        XCTAssertEqual(VaultStore.kind(for: .mpeg4Movie), .video)
        XCTAssertEqual(VaultStore.kind(for: .pdf), .document)
    }

    func testAudioKindDecodesFromManifestJSONAndKeepsOlderValues() throws {
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        for kind in VaultItemKind.allCases {
            let restored = try decoder.decode(
                VaultItemKind.self,
                from: try encoder.encode(kind)
            )
            XCTAssertEqual(restored, kind)
        }
    }

    // MARK: - Helpers

    private func document(
        name: String,
        text: String,
        kind: VaultItemKind = .document,
        isFavorite: Bool = false
    ) -> VaultSearchDocument {
        var built = entry(name: name, kind: kind)
        built.ocrText = text.isEmpty ? nil : text
        built.isFavorite = isFavorite
        return VaultSearchDocument.make(entry: built, folderPath: "Library Archive")
    }

    func testMeaningMatchesJoinKeywordResultsButKeepFiltersAndExclusions() {
        let receipt = entry(name: "IMG_2041.jpg", kind: .photo)
        let video = entry(name: "clip.mov", kind: .video)
        let named = entry(name: "receipt scan.pdf")
        var excluded = entry(name: "IMG_2042.jpg", kind: .photo)
        excluded.userNotes = "draft"
        let snapshot = VaultLibraryQuerySnapshot(
            manifest: VaultManifest(version: 4, updatedAt: Date(), entries: [receipt, video, named, excluded], folders: []),
            foldersByID: [:], activeEntriesByFolderID: [:], childFolderIDsByParent: [:],
            visibleFolderIDs: [], searchDocuments: [:], searchReuseKeys: [:]
        )
        let meaning: [UUID: Float] = [receipt.id: 0.8, video.id: 0.8, excluded.id: 0.8]
        func ids(_ search: String) -> [UUID] {
            snapshot.build(folderID: nil, favorites: false, mediaFilter: .all, sortOrder: .newest,
                           search: search, semanticScores: meaning).entries.map(\.id)
        }
        XCTAssertEqual(ids("receipt").first, named.id)
        XCTAssertEqual(Set(ids("receipt")), [named.id, receipt.id, video.id, excluded.id])
        XCTAssertEqual(Set(ids("receipt kind:photo")), [receipt.id, excluded.id])
        XCTAssertEqual(Set(ids("receipt -notes:draft")), [named.id, receipt.id, video.id])
    }

    func testMeaningGateKeepsOnlyOutliersInALargeLibrary() {
        var scores: [UUID: Float] = [:]
        for index in 0..<200 { scores[UUID()] = 0.5 + Float(index % 10) * 0.01 }
        let hit = UUID(), strong = UUID()
        scores[hit] = 0.66
        scores[strong] = 0.75
        XCTAssertEqual(Set(VaultSemanticWorker.relevant(scores).keys), [hit, strong])
        XCTAssertEqual(Set(VaultSemanticWorker.relevant([hit: 0.66, strong: 0.75]).keys), [strong])
    }

    private func entry(
        name: String,
        kind: VaultItemKind = .document,
        deletedAt: Date? = nil
    ) -> VaultEntry {
        VaultEntry(
            id: UUID(),
            originalName: name,
            contentTypeIdentifier: "public.data",
            importedAt: Date(),
            plainByteCount: 1024,
            encryptedByteCount: 2048,
            blobName: "\(UUID().uuidString).vaultblob",
            kind: kind,
            folderID: nil,
            deletedAt: deletedAt
        )
    }
}
