import AVFoundation
import Foundation
import Speech
import UniformTypeIdentifiers

/// On-device speech transcription for audio and video.
///
/// This is the audio counterpart to `VaultOCRService`: images and PDFs already
/// become searchable text, but a voice memo or a talk recording was opaque.
/// Transcripts are stored in the encrypted manifest exactly like OCR text and
/// never leave the device — `requiresOnDeviceRecognition` is enforced, so a
/// recognizer without local support simply produces nothing rather than
/// silently sending audio to a server.
enum VaultTranscriptionService {
    static let currentVersion = 1
    static let maximumStoredCharacters = 500_000
    /// Bounds the work per item; long recordings still transcribe, but a
    /// multi-hour file will not monopolize the indexer.
    static let maximumDuration: TimeInterval = 60 * 30

    static func supports(_ type: UTType) -> Bool {
        type.conforms(to: .audio) || type.conforms(to: .movie) || type.conforms(to: .video)
    }

    /// Requests speech permission. Recognition is on-device, but iOS still
    /// gates the API behind user consent.
    static func requestAuthorization() async -> Bool {
        let status = SFSpeechRecognizer.authorizationStatus()
        if status == .authorized { return true }
        guard status == .notDetermined else { return false }
        return await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { newStatus in
                continuation.resume(returning: newStatus == .authorized)
            }
        }
    }

    static var isAvailable: Bool {
        guard let recognizer = SFSpeechRecognizer() else { return false }
        return recognizer.isAvailable && recognizer.supportsOnDeviceRecognition
    }

    static func transcribe(url: URL) async -> String? {
        guard let recognizer = SFSpeechRecognizer(), recognizer.isAvailable else { return nil }
        // Refuse to proceed if the device cannot do this locally. Sending vault
        // audio to a network recognizer would violate the app's core promise.
        guard recognizer.supportsOnDeviceRecognition else { return nil }
        guard await requestAuthorization() else { return nil }

        let asset = AVURLAsset(url: url)
        if let duration = try? await asset.load(.duration) {
            let seconds = CMTimeGetSeconds(duration)
            if seconds.isFinite, seconds > maximumDuration { return nil }
        }
        guard (try? await asset.load(.isReadable)) == true else { return nil }

        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false

        let text: String? = await withCheckedContinuation { continuation in
            let box = TranscriptionResumeBox()
            recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    _ = error
                    if box.claim() { continuation.resume(returning: nil) }
                    return
                }
                guard let result, result.isFinal else { return }
                if box.claim() {
                    continuation.resume(returning: result.bestTranscription.formattedString)
                }
            }
        }

        guard let text else { return nil }
        return normalized(text)
    }

    static func normalized(_ value: String) -> String? {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return trimmed.count > maximumStoredCharacters
            ? String(trimmed.prefix(maximumStoredCharacters))
            : trimmed
    }
}

/// Guarantees a recognition continuation resumes exactly once, since the
/// callback can fire for both a final result and a subsequent error.
private final class TranscriptionResumeBox: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
