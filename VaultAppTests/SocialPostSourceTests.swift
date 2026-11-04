import UniformTypeIdentifiers
import XCTest
@testable import VaultApp

final class SocialPostSourceTests: XCTestCase {
    private func post(_ url: String, title: String? = nil, name: String = "post.ctxpost") -> VaultEntry {
        var entry = VaultEntry(
            id: UUID(), originalName: name, contentTypeIdentifier: UTType.contextSocialPost.identifier,
            importedAt: Date(), plainByteCount: 1, encryptedByteCount: 1, blobName: "a.vaultblob",
            kind: .other, folderID: nil, deletedAt: nil
        )
        entry.sourceURL = url
        entry.linkTitle = title
        return entry
    }

    func testInstagramPostUsesHandleFromArchivedTitle() {
        let source = SocialPostSource(entry: post("https://www.instagram.com/p/ABC123/", title: "Japan Travels (@JapanTravels)"))
        XCTAssertEqual(source?.platform, .instagram)
        XCTAssertEqual(source?.accountKey, "japantravels")
        XCTAssertEqual(source?.accountTitle, "@JapanTravels")
    }

    func testFallsBackToURLAndArchiveName() {
        XCTAssertEqual(SocialPostSource(entry: post("https://x.com/nasa/status/1"))?.accountKey, "nasa")
        XCTAssertEqual(SocialPostSource(entry: post("https://www.tiktok.com/@chef.k/video/9"))?.accountKey, "chef.k")
        XCTAssertEqual(SocialPostSource(entry: post("https://www.reddit.com/r/Japan/comments/x/y"))?.accountTitle, "r/Japan")
        XCTAssertEqual(SocialPostSource(entry: post("https://www.instagram.com/reel/XYZ/", name: "japantravels-XYZ.ctxpost"))?.accountKey, "japantravels")
        let unknown = SocialPostSource(entry: post("https://www.instagram.com/p/XYZ/", name: "instagram-post-XYZ.ctxpost"))
        XCTAssertEqual(unknown?.platform, .instagram)
        XCTAssertNil(unknown?.accountKey)
    }

    func testGroupsCountPlatformsAndAccounts() {
        let sources = [
            post("https://x.com/a/status/1"), post("https://x.com/a/status/2"),
            post("https://x.com/b/status/3"), post("https://www.instagram.com/p/1/", title: "@c")
        ].compactMap(SocialPostSource.init(entry:))
        let groups = SocialSourceGroup.make(from: sources)
        XCTAssertEqual(groups.map(\.platform), [.x, .instagram])
        XCTAssertEqual(groups[0].accounts.map(\.key), ["a", "b"])
        XCTAssertEqual(groups[0].accounts.first?.count, 2)
    }
}
