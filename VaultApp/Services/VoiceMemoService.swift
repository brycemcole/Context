import Foundation
import UniformTypeIdentifiers

/// Voice memos recorded inside the app. Audio lands in the vault as a normal
/// encrypted `.audio` entry, so the audio player, transcription, and search
/// all treat it like any other imported recording.
enum VoiceMemoService {
    static let maximumRecordingBytes = 512 * 1_024 * 1_024

    static func displayTitle(for date: Date) -> String {
        "Voice Memo " + date.formatted(date: .abbreviated, time: .shortened)
    }

    /// Sort-friendly blob name: `Voice-Memo-2026-09-07-1432.m4a`.
    static func fileBase(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd-HHmm"
        return "Voice-Memo-\(formatter.string(from: date))"
    }

    static func makeImportPayload(audioData: Data, recordedAt: Date) -> ImportPayload {
        ImportPayload(
            data: audioData,
            originalName: "\(fileBase(for: recordedAt)).m4a",
            contentType: .mpeg4Audio,
            kind: .audio,
            capturedAt: recordedAt,
            sourceApplication: "Context",
            displayTitle: displayTitle(for: recordedAt),
            displaySubtitle: "Recorded in Context"
        )
    }
}
