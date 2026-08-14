import AVFoundation

@MainActor
protocol MediaPlaybackAudioSessionConfiguring {
    func activateForMoviePlayback() throws
}

extension AVAudioSession: MediaPlaybackAudioSessionConfiguring {
    func activateForMoviePlayback() throws {
        try setCategory(
            .playback,
            mode: .moviePlayback,
            options: [.allowAirPlay]
        )
        try setActive(true)
    }
}

@MainActor
enum MediaPlaybackAudioSession {
    static func prepare(
        _ player: AVPlayer,
        session: MediaPlaybackAudioSessionConfiguring = AVAudioSession.sharedInstance()
    ) {
        try? session.activateForMoviePlayback()
        player.isMuted = false
        player.volume = 1
    }
}
