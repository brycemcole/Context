import AVFoundation
import SwiftUI

struct AudioPlayerRequest: Identifiable {
    let id = UUID()
    let entry: VaultEntry
    let asset: AVURLAsset
    // Keeps the streaming resource loader delegate alive for as long as this
    // request (and the player built from it) is in use; AVFoundation only
    // holds a weak reference. `nil` when playing from a fully-decrypted file.
    let retained: AnyObject?
}

/// Full-screen player for audio entries: scrubbing, skip buttons, and
/// variable playback speed over the decrypted (or range-decrypted) asset.
/// Background playback continues because the app already declares the
/// `audio` background mode and the session uses the playback category.
struct AudioPlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var model: VaultViewModel
    let request: AudioPlayerRequest

    @State private var player: AVPlayer
    @State private var timeObserver: Any?
    @State private var endObserver: NSObjectProtocol?
    @State private var currentSeconds: Double = 0
    @State private var durationSeconds: Double = 0
    @State private var isPlaying = false
    @State private var playbackRate: Float = 1
    @State private var isSeeking = false
    @State private var showTranscript = false

    static let supportedRates: [Float] = [0.5, 0.75, 1, 1.25, 1.5, 2]

    private var isHidden: Bool { model.entryIsInHiddenFolder(request.entry) }
    private var entryTitle: String {
        request.entry.linkTitle ?? request.entry.bookTitle ?? request.entry.originalName
    }
    /// Prefer the live manifest entry so a transcript produced moments ago in
    /// this session shows up without reopening the player.
    private var transcript: String? {
        model.entry(withID: request.entry.id)?.transcriptText ?? request.entry.transcriptText
    }

    init(model: VaultViewModel, request: AudioPlayerRequest) {
        self.model = model
        self.request = request
        let player = AVPlayer(playerItem: AVPlayerItem(asset: request.asset))
        player.allowsExternalPlayback = true
        player.audiovisualBackgroundPlaybackPolicy = model.entryIsInHiddenFolder(request.entry) ? .pauses : .continuesIfPossible
        _player = State(initialValue: player)
    }

    var body: some View {
        ZStack {
            LinearGradient(
                colors: [Color(white: 0.16), Color.black],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack(spacing: 28) {
                artwork
                VStack(spacing: 6) {
                    Text(entryTitle)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white)
                        .lineLimit(2)
                        .multilineTextAlignment(.center)
                    Text("\(request.entry.displaySize) • \(request.entry.importedAt.formatted(date: .abbreviated, time: .omitted))")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 24)

                VStack(spacing: 4) {
                    Slider(
                        value: Binding(
                            get: { min(currentSeconds, max(durationSeconds, 0.001)) },
                            set: { newValue in
                                isSeeking = true
                                currentSeconds = newValue
                            }
                        ),
                        in: 0...max(durationSeconds, 0.001)
                    ) { ended in
                        guard ended else { return }
                        let target = CMTime(seconds: currentSeconds, preferredTimescale: 600)
                        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
                        isSeeking = false
                    }
                    .tint(.white)
                    HStack {
                        Text(timeLabel(currentSeconds))
                        Spacer()
                        Text(timeLabel(max(durationSeconds - currentSeconds, 0)))
                    }
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 28)

                HStack(spacing: 40) {
                    Button {
                        seek(by: -15)
                    } label: {
                        Image(systemName: "gobackward.15")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .accessibilityLabel("Back 15 Seconds")

                    Button {
                        togglePlayback()
                    } label: {
                        Image(systemName: isPlaying ? "pause.circle.fill" : "play.circle.fill")
                            .font(.system(size: 72))
                            .foregroundStyle(.white)
                    }
                    .accessibilityLabel(isPlaying ? "Pause" : "Play")

                    Button {
                        seek(by: 15)
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(.title2.weight(.semibold))
                            .foregroundStyle(.white)
                    }
                    .accessibilityLabel("Forward 15 Seconds")
                }

                Menu {
                    ForEach(Self.supportedRates, id: \.self) { rate in
                        Button {
                            setRate(rate)
                        } label: {
                            HStack {
                                Text(rate == 1 ? "Normal" : "\(String(format: "%.2g", rate))×")
                                if playbackRate == rate {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Label(rateLabel, systemImage: "speedometer")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                        .background(.white.opacity(0.14), in: Capsule())
                }
                .accessibilityLabel("Playback Speed")

                if let transcript {
                    Button {
                        showTranscript = true
                    } label: {
                        Label("Show Transcript", systemImage: "text.quote")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 8)
                            .background(.white.opacity(0.14), in: Capsule())
                    }
                    .accessibilityLabel("Show Transcript")
                }
            }
            .padding(.bottom, 32)
        }
        .statusBarHidden(true)
        .modifier(ViewerSwipeToDismiss())
        .sheet(isPresented: $showTranscript) {
            if let transcript {
                NavigationStack {
                    ScrollView {
                        Text(transcript)
                            .font(.system(.body, design: .serif))
                            .lineSpacing(4)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                            .textSelection(.enabled)
                    }
                    .navigationTitle("Transcript")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { showTranscript = false }
                        }
                    }
                }
                .presentationDetents([.medium, .large])
            }
        }
        .onAppear {
            MediaPlaybackAudioSession.prepare(player)
            attachObservers()
            player.play()
            isPlaying = true
        }
        .onChange(of: scenePhase) { _, phase in
            if (phase == .inactive || phase == .background) && isHidden { player.pause() }
        }
        .onDisappear {
            player.pause()
            if let timeObserver {
                player.removeTimeObserver(timeObserver)
                self.timeObserver = nil
            }
            if let endObserver {
                NotificationCenter.default.removeObserver(endObserver)
                self.endObserver = nil
            }
        }
    }

    private var artwork: some View {
        ZStack {
            Circle()
                .fill(.white.opacity(0.10))
                .frame(width: 168, height: 168)
            Circle()
                .fill(.white.opacity(0.06))
                .frame(width: 128, height: 128)
            Image(systemName: "waveform")
                .font(.system(size: 56, weight: .medium))
                .foregroundStyle(.white)
        }
    }

    private var rateLabel: String {
        playbackRate == 1 ? "Normal Speed" : "\(String(format: "%.2g", playbackRate))× Speed"
    }

    private func attachObservers() {
        guard timeObserver == nil else { return }
        timeObserver = player.addPeriodicTimeObserver(
            forInterval: CMTime(seconds: 0.25, preferredTimescale: 600),
            queue: .main
        ) { time in
            guard !isSeeking else { return }
            currentSeconds = time.seconds
            isPlaying = player.timeControlStatus == .playing || player.timeControlStatus == .waitingToPlayAtSpecifiedRate
        }
        let durationAsset = request.asset
        Task {
            if let duration = try? await durationAsset.load(.duration) {
                durationSeconds = duration.seconds.isFinite && duration.seconds > 0 ? duration.seconds : 0
            }
        }
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: player.currentItem,
            queue: .main
        ) { _ in
            Task { @MainActor in
                isPlaying = false
                currentSeconds = durationSeconds
            }
        }
    }

    private func togglePlayback() {
        if isPlaying, player.timeControlStatus == .playing {
            player.pause()
            isPlaying = false
        } else {
            if durationSeconds > 0, currentSeconds >= durationSeconds - 0.2 {
                player.seek(to: .zero)
            }
            player.play()
            isPlaying = true
        }
    }

    private func seek(by offset: Double) {
        let target = CMTime(
            seconds: min(max(currentSeconds + offset, 0), max(durationSeconds, 0)),
            preferredTimescale: 600
        )
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        currentSeconds = target.seconds
    }

    private func setRate(_ rate: Float) {
        playbackRate = rate
        player.defaultRate = rate
        if player.timeControlStatus == .playing {
            player.rate = rate
        }
    }

    private func timeLabel(_ seconds: Double) -> String {
        let total = Int(seconds.rounded())
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let secs = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, secs)
        }
        return String(format: "%d:%02d", minutes, secs)
    }
}
