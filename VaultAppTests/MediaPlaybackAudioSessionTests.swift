import AVFoundation
import XCTest
@testable import VaultApp

final class MediaPlaybackAudioSessionTests: XCTestCase {
    @MainActor
    func testVideoPlaybackActivatesAudioAndUnmutesPlayer() {
        let session = AudioSessionSpy()
        let player = AVPlayer()
        player.isMuted = true
        player.volume = 0

        MediaPlaybackAudioSession.prepare(player, session: session)

        XCTAssertEqual(session.activationCount, 1)
        XCTAssertFalse(player.isMuted)
        XCTAssertEqual(player.volume, 1)
    }

    func testCompressionMayNotReplaceAudibleSourceWithSilentOutput() {
        XCTAssertFalse(
            LargeMediaCompressionService.preservesRequiredAudio(
                sourceHasAudio: true,
                outputHasAudio: false
            )
        )
        XCTAssertTrue(
            LargeMediaCompressionService.preservesRequiredAudio(
                sourceHasAudio: true,
                outputHasAudio: true
            )
        )
        XCTAssertTrue(
            LargeMediaCompressionService.preservesRequiredAudio(
                sourceHasAudio: false,
                outputHasAudio: false
            )
        )
    }

    @MainActor
    private final class AudioSessionSpy: MediaPlaybackAudioSessionConfiguring {
        var activationCount = 0

        func activateForMoviePlayback() throws {
            activationCount += 1
        }
    }
}
