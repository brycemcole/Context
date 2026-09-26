import AVFoundation
import SwiftUI

/// In-app voice journal recorder. Records AAC into a temp file, then imports
/// the finished memo into the vault where transcription and encrypted search
/// pick it up like any other audio.
struct VoiceMemoRecorderView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var model: VaultViewModel

    @State private var recorder: AVAudioRecorder?
    @State private var recordingURL: URL?
    @State private var isRecording = false
    @State private var isFinishing = false
    @State private var elapsedSeconds: TimeInterval = 0
    @State private var level: Double = 0
    @State private var meterTimer: Timer?
    @State private var levelHistory: [Double] = Array(repeating: 0, count: 36)

    var body: some View {
        NavigationStack {
            VStack(spacing: 32) {
                Text(isRecording ? "Recording…" : "Ready to record")
                    .font(.headline)
                    .foregroundStyle(isRecording ? Color.red : Color.secondary)

                waveform

                Text(timeLabel(elapsedSeconds))
                    .font(.system(size: 44, weight: .light, design: .monospaced))
                    .monospacedDigit()

                Button {
                    toggleRecording()
                } label: {
                    ZStack {
                        Circle()
                            .fill(isRecording ? Color.red : Color.accentColor)
                            .frame(width: 92, height: 92)
                        RoundedRectangle(cornerRadius: isRecording ? 8 : 40)
                            .fill(.white)
                            .frame(width: isRecording ? 34 : 60, height: isRecording ? 34 : 60)
                            .animation(.snappy(duration: 0.18), value: isRecording)
                    }
                }
                .disabled(isFinishing)
                .accessibilityLabel(isRecording ? "Stop Recording" : "Start Recording")

                Text("Memos are encrypted into this vault, transcribed on-device, and become searchable.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 32)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color(.systemGroupedBackground))
            .navigationTitle("Voice Journal")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") {
                        stopMetering()
                        recorder?.stop()
                        if let recordingURL {
                            try? FileManager.default.removeItem(at: recordingURL)
                        }
                        dismiss()
                    }
                    .disabled(isFinishing)
                }
                ToolbarItem(placement: .confirmationAction) {
                    if isFinishing {
                        ProgressView()
                    }
                }
            }
        }
        .interactiveDismissDisabled(isRecording || isFinishing)
        .onDisappear {
            stopMetering()
            recorder?.stop()
        }
    }

    private var waveform: some View {
        HStack(spacing: 3) {
            ForEach(levelHistory.indices, id: \.self) { index in
                Capsule()
                    .fill(isRecording ? Color.accentColor : Color.secondary.opacity(0.35))
                    .frame(width: 4, height: 8 + CGFloat(levelHistory[index]) * 64)
            }
        }
        .frame(height: 80)
        .animation(.snappy(duration: 0.1), value: levelHistory)
    }

    private func toggleRecording() {
        if isRecording {
            finishRecording()
        } else {
            Task { await startRecording() }
        }
    }

    private func startRecording() async {
        let granted = await withCheckedContinuation { continuation in
            AVAudioApplication.requestRecordPermission { granted in
                continuation.resume(returning: granted)
            }
        }
        guard granted else {
            model.errorMessage = "Microphone access is required to record voice memos."
            return
        }
        let session = AVAudioSession.sharedInstance()
        do {
            try session.setCategory(.playAndRecord, mode: .default, options: [.defaultToSpeaker])
            try session.setActive(true)
            let url = FileManager.default.temporaryDirectory
                .appendingPathComponent("voicememo-\(UUID().uuidString).m4a")
            let settings: [String: Any] = [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
            ]
            let newRecorder = try AVAudioRecorder(url: url, settings: settings)
            newRecorder.isMeteringEnabled = true
            guard newRecorder.prepareToRecord(), newRecorder.record() else {
                model.errorMessage = "Recording could not start."
                return
            }
            recordingURL = url
            recorder = newRecorder
            elapsedSeconds = 0
            isRecording = true
            startMetering()
        } catch {
            model.errorMessage = error.localizedDescription
        }
    }

    private func finishRecording() {
        guard let recorder, let recordingURL else { return }
        isFinishing = true
        stopMetering()
        recorder.stop()
        isRecording = false
        Task {
            await save(recordingURL: recordingURL, recordedAt: Date())
        }
    }

    private func save(recordingURL: URL, recordedAt: Date) async {
        defer {
            try? FileManager.default.removeItem(at: recordingURL)
            isFinishing = false
        }
        let data = (try? Data(contentsOf: recordingURL, options: [.mappedIfSafe])) ?? Data()
        guard !data.isEmpty, data.count <= VoiceMemoService.maximumRecordingBytes else {
            model.errorMessage = "The recording could not be read."
            return
        }
        let imported = await model.importVoiceMemo(
            VoiceMemoService.makeImportPayload(audioData: data, recordedAt: recordedAt)
        )
        if imported {
            dismiss()
        }
    }

    private func startMetering() {
        stopMetering()
        let timer = Timer(timeInterval: 0.1, repeats: true) { _ in
            guard let recorder else { return }
            recorder.updateMeters()
            let decibels = recorder.averagePower(forChannel: 0)
            level = min(max((Double(decibels) + 60) / 60, 0), 1)
            elapsedSeconds = recorder.currentTime
            levelHistory.removeFirst()
            levelHistory.append(level)
        }
        RunLoop.main.add(timer, forMode: .common)
        meterTimer = timer
    }

    private func stopMetering() {
        meterTimer?.invalidate()
        meterTimer = nil
        level = 0
    }

    private func timeLabel(_ seconds: TimeInterval) -> String {
        let total = Int(seconds.rounded(.down))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
