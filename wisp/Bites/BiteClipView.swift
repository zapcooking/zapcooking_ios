import AVFoundation
import SwiftUI

/// The moving picture of one clip. A tap pauses it, and plays it again.
///
/// With autoplay off, or Reduce Motion on, it shows the cover and waits for a tap. With media
/// loading off, nothing is downloaded before that tap either.
struct BiteClipView: View {
    let video: BiteVideo
    /// The clip on screen, with nothing over it.
    let active: Bool
    let muted: Bool
    let online: Bool
    private let onSkip: () -> Void

    @State private var holder = Holder()
    /// What the cook last tapped, until the clip leaves the screen.
    @State private var tapped: Bool?
    @State private var hasPicture = false
    @Environment(AppSettings.self) private var settings
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(_ video: BiteVideo, active: Bool, muted: Bool, online: Bool, onSkip: @escaping () -> Void) {
        self.video = video
        self.active = active
        self.muted = muted
        self.online = online
        self.onSkip = onSkip
    }

    /// Makes the player once. In `init` there would be a new one for every redraw.
    private final class Holder {
        private var player: BitePlayer?

        func player(for video: BiteVideo, _ onSkip: @escaping () -> Void) -> BitePlayer {
            if let player { return player }
            let new = BitePlayer(video, onSkip: onSkip)
            player = new
            return new
        }
    }

    private var player: BitePlayer { holder.player(for: video, onSkip) }

    private var autoplay: Bool { settings.autoLoadMedia && settings.videoAutoplay && !reduceMotion }

    private var wish: BitePlayer.Wish {
        .init(active: active, load: autoplay || tapped != nil, play: tapped ?? autoplay, muted: muted, online: online)
    }

    /// Without sound, music from another app goes on.
    private func takeSound() {
        if muted { MediaAudioSession.activateMixed() } else { MediaAudioSession.activateExclusive() }
    }

    var body: some View {
        GeometryReader { frame in
            let fills = BiteRules.fillsFrame(clip: player.size, frame: frame.size)
            ZStack {
                Color.black
                BiteLayer(player: player.player, fills: fills) { hasPicture = $0 }
                if !hasPicture, settings.autoLoadMedia || tapped != nil, let poster = video.poster.flatMap(URL.init) {
                    AsyncImage(url: poster) { image in
                        image.resizable().aspectRatio(contentMode: fills ? .fill : .fit)
                    } placeholder: { Color.clear }
                }
                if active, !wish.play {
                    Image(systemName: "play.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.white)
                        .frame(width: 72, height: 72)
                        .background(.black.opacity(0.6), in: Circle())
                } else if active, player.isStalled {
                    ProgressView()
                        .controlSize(.large)
                        .tint(.white)
                        .frame(width: 72, height: 72)
                        .background(.black.opacity(0.6), in: Circle())
                }
            }
            .frame(width: frame.size.width, height: frame.size.height)
            .clipped()
        }
        .contentShape(Rectangle())
        .onTapGesture { tapped = !wish.play }
        // One thing for VoiceOver, instead of a picture, a sign and a cover.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(BitesText.video)
        .accessibilityValue(active && wish.play && player.isStalled ? BitesText.loading : "")
        .accessibilityHint(wish.play ? BitesText.pause : BitesText.play)
        .accessibilityAddTraits([.isButton, .startsMediaSession])
        .accessibilityAction { tapped = !wish.play }
        .onAppear { player.update(wish) }
        .onChange(of: wish) { _, new in player.update(new) }
        .onChange(of: active, initial: true) { _, now in
            if now { takeSound() } else { tapped = nil }
        }
        .onChange(of: muted) { if active { takeSound() } }
        .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { note in
            let type = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if type == AVAudioSession.InterruptionType.ended.rawValue { player.resume() }
        }
        .onDisappear { player.close() }
    }
}

private struct BiteLayer: UIViewRepresentable {
    let player: AVPlayer
    let fills: Bool
    let onPicture: (Bool) -> Void

    final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        var watch: NSKeyValueObservation?
    }

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.isUserInteractionEnabled = false
        view.playerLayer.player = player
        let onPicture = onPicture
        view.watch = view.playerLayer.observe(\.isReadyForDisplay) { layer, _ in
            let ready = layer.isReadyForDisplay
            Task { @MainActor in onPicture(ready) }
        }
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {
        if view.playerLayer.player !== player { view.playerLayer.player = player }
        let gravity: AVLayerVideoGravity = fills ? .resizeAspectFill : .resizeAspect
        if view.playerLayer.videoGravity != gravity { view.playerLayer.videoGravity = gravity }
    }

    static func dismantleUIView(_ view: LayerView, coordinator: ()) {
        view.watch = nil
        view.playerLayer.player = nil
    }
}

/// What Bites says. Not translated yet, and all of it needs Seth's yes in a test build.
enum BitesText {
    static let name = "Bites"
    static let back = "Back"
    static let viewRecipe = "View recipe"
    static let end = "You've seen all the Bites for now."
    static let empty = "No Bites yet."
    static let failed = "We couldn't load Bites. Check your connection and try again."
    static let offline = "You're offline. Bites will load when you're connected again."
    static let tryAgain = "Try again"
    static let more = "more"
    static let less = "less"
    static let options = "More options"
    static let share = "Share"
    static let soundOn = "Turn sound on"
    static let soundOff = "Turn sound off"
    static func videoBy(_ name: String) -> String { "Video by \(name)" }
    static let video = "Video"
    static let loading = "Loading"
    static let play = "Plays the video"
    static let pause = "Pauses the video"
    static let delete = "Delete"
    static let deleteTitle = "Delete this Bite?"
    static func deleteBody(others: Int) -> String {
        let body = "It will be removed from Bites. Copies may still show in other apps, and the video file stays on the server it was uploaded to."
        if others == 0 { return body }
        return "\(body) This also deletes \(others) other \(others == 1 ? "post" : "posts") of the same video."
    }
    static let deleting = "Deleting..."
    static let deleted = "Bite deleted."
    /// Under "Bite deleted."
    static let deletedPartly = "Some servers haven't confirmed, so it may still show in other apps."
    static let deleteUnconfirmed = "We couldn't confirm that your Bite was deleted. It may still be up. Try again."
    static let notDeleted = "Your Bite wasn't deleted."
    /// On a clip's own page.
    static let deletedPage = "This Bite was deleted."
    static let deletedByCreator = "This Bite was deleted by its creator."
    static let moreBites = "More Bites"
    static let cancel = "Cancel"
    static let ok = "OK"
}
