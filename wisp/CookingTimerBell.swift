import AVFoundation

/// Rings when a timer finishes while the app is open.
@MainActor
protocol CookingTimerRinging: AnyObject {
    func ring()
    func stop()
}

/// The egg timer bell. The background notification plays the same file, so a
/// finished timer sounds the same whether the app is open or not.
///
/// It is an alarm the user set, so the notification sound settings don't apply
/// and it rings with the silent switch on.
@MainActor
final class CookingTimerBell: CookingTimerRinging {
    /// iOS plays its default sound instead of a notification sound over 30
    /// seconds, so the file has to stay under that.
    nonisolated static let resource = "timer_bell"
    nonisolated static let fileExtension = "caf"
    nonisolated static var fileName: String { "\(resource).\(fileExtension)" }

    private var player: AVAudioPlayer?

    func ring() {
        #if os(iOS) || os(tvOS) || os(visionOS)
        let session = AVAudioSession.sharedInstance()
        // Changing the category would cut off a recording in progress.
        if session.category != .playback, session.category != .playAndRecord {
            try? session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        }
        try? session.setActive(true, options: [])
        #endif
        if player == nil, let url = Bundle.main.url(forResource: Self.resource, withExtension: Self.fileExtension) {
            player = try? AVAudioPlayer(contentsOf: url)
            // Twice through is just under a minute, about as long as on Android.
            player?.numberOfLoops = 1
        }
        player?.currentTime = 0
        player?.play()
    }

    func stop() {
        player?.stop()
    }
}
