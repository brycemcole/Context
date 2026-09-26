import AVFoundation
import ImageIO
import UIKit
import XCTest
@testable import VaultApp

final class MediaPlaybackAudioSessionTests: XCTestCase {
    @MainActor
    func testGIFDisplaysDifferentFramesAndStopsWhenDeselected() async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("gif")
        defer { try? FileManager.default.removeItem(at: url) }
        let destination = try XCTUnwrap(CGImageDestinationCreateWithURL(url as CFURL, "com.compuserve.gif" as CFString, 2, nil))
        CGImageDestinationSetProperties(destination, [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 0]] as CFDictionary)
        for color in [UIColor.red, UIColor.blue] {
            let frame = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
            }
            CGImageDestinationAddImage(destination, try XCTUnwrap(frame.cgImage), [kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1]] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        XCTAssertTrue(VaultImageLoader.isAnimatedGIF(at: url))
        let poster = try XCTUnwrap(VaultImageLoader.downsampledImage(at: url))
        XCTAssertNil(poster.images)
        let view = UIImageView(image: poster)
        let playback = VaultGIFPlayback()
        defer { playback.stop() }
        playback.update(url: url, isPlaying: true, imageView: view)
        var frames = Set<Data>()
        for _ in 0..<20 {
            try await Task.sleep(for: .milliseconds(40))
            frames.insert(try XCTUnwrap(view.image?.pngData()))
        }
        XCTAssertGreaterThanOrEqual(frames.count, 2)
        playback.update(url: url, isPlaying: false, imageView: view)
        let pausedFrame = view.image
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(view.image === pausedFrame)
        playback.update(url: url, isPlaying: true, imageView: view)
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertFalse(view.image === pausedFrame)
        playback.stop()
        let stoppedFrame = view.image
        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(view.image === stoppedFrame)
    }

    @MainActor
    func testPNGIsNotTreatedAsAnimatedGIF() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString).appendingPathExtension("png")
        defer { try? FileManager.default.removeItem(at: url) }
        let image = UIGraphicsImageRenderer(size: CGSize(width: 24, height: 24)).image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 24, height: 24))
        }
        try XCTUnwrap(image.pngData()).write(to: url)
        XCTAssertFalse(VaultImageLoader.isAnimatedGIF(at: url))
        XCTAssertNotNil(VaultImageLoader.downsampledImage(at: url))
    }

    func testOnlyLatestTapOpensInEitherDownloadCompletionOrder() {
        for completionOrder in [[0, 1], [1, 0]] {
            var selection = VaultOpeningSelection()
            let requests = [selection.begin(), selection.begin()]
            var completedDownloads: [Int] = []
            var presentedItems: [Int] = []
            for index in completionOrder {
                completedDownloads.append(index)
                if selection.claim(requests[index]) { presentedItems.append(index) }
            }
            XCTAssertEqual(Set(completedDownloads), [0, 1])
            XCTAssertEqual(presentedItems, [1])
        }
    }

    func testDismissedOrAlreadyPresentedRequestCannotReopen() {
        var selection = VaultOpeningSelection()
        let dismissed = selection.begin()
        selection.invalidate()
        XCTAssertFalse(selection.claim(dismissed))
        let current = selection.begin()
        XCTAssertTrue(selection.claim(current))
        XCTAssertFalse(selection.claim(current))
        XCTAssertFalse(selection.claim(dismissed))
    }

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
