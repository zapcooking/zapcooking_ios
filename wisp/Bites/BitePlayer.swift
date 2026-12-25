import AVFoundation
import Observation

/// Plays one Bites clip, looping. Make one for the clip on screen and one for the clip after
/// it, and `close` it when the clip is neither.
@Observable
@MainActor
final class BitePlayer {
    /// What the screen wants. Give it a new one whenever something changes.
    struct Wish: Equatable {
        /// This is the clip on screen.
        var active = false
        var load = false
        var play = false
        var muted = true
        var online = true
    }

    nonisolated struct Timing {
        /// Not a byte arrived for this long: skip the clip.
        var giveUp: TimeInterval = 10
        /// The phone says it's offline a moment after a video fails for that reason.
        var offlineNotice: TimeInterval = 1
        /// Between tries, when a clip that was playing can't go on.
        var retry: TimeInterval = 3
        /// A shorter wait than this isn't worth a loading sign.
        var stall: TimeInterval = 0.5
        /// Between looks whether a clip can be opened again.
        var look: TimeInterval = 0.25
    }

    let player = AVPlayer()
    /// Upright, as it's shown. From the event until the video says.
    private(set) var size: CGSize
    private(set) var isPlaying = false
    /// It should be playing, and is waiting for more of the video.
    private(set) var isStalled = false

    @ObservationIgnored private let video: BiteVideo
    @ObservationIgnored private let store: BiteStore
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let onSkip: () -> Void

    @ObservationIgnored private var wish = Wish()
    @ObservationIgnored private var clip: BiteClip?
    @ObservationIgnored private var item: AVPlayerItem?
    /// Which of the video's addresses is being tried.
    @ObservationIgnored private var address = 0
    @ObservationIgnored private var isReady = false
    /// The clip's index was there when it was opened.
    @ObservationIgnored private var hadIndex = false
    /// Every address failed, or nothing arrived.
    @ObservationIgnored private var failed = false
    @ObservationIgnored private var failedOffline = false
    @ObservationIgnored private var tooLong = false
    /// It has played, so it stays, and is tried again.
    @ObservationIgnored private var played = false
    /// Where it stopped, until it plays again.
    @ObservationIgnored private var resumeAt = CMTime.zero
    /// Off once the phone turned out to be full: then the system streams the clip.
    @ObservationIgnored private var saves = true

    @ObservationIgnored private var next: Task<Void, Never>?
    @ObservationIgnored private var stalling: Task<Void, Never>?
    @ObservationIgnored private var reopening: Task<Void, Never>?
    @ObservationIgnored private var playerWatch: NSKeyValueObservation?
    @ObservationIgnored private var itemWatches: [NSKeyValueObservation] = []
    @ObservationIgnored private var notices: [any NSObjectProtocol] = []

    /// `onSkip`: this clip can't be a Bite here. Every address failed or nothing arrived in
    /// time while online, or it turned out too long. Called at most once.
    init(_ video: BiteVideo, store: BiteStore? = nil, timing: Timing = Timing(), onSkip: @escaping () -> Void) {
        self.video = video
        self.store = store ?? .shared
        self.timing = timing
        self.onSkip = onSkip
        size = video.size
        player.actionAtItemEnd = .none
        // A clip on the TV would stay there while the cook swipes on.
        player.allowsExternalPlayback = false
        playerWatch = player.observe(\.timeControlStatus) { [weak self] _, _ in
            Task { @MainActor [weak self] in self?.playerChanged() }
        }
    }

    func update(_ new: Wish) {
        guard new != wish else { return }
        wish = new
        if player.isMuted != new.muted { player.isMuted = new.muted }
        if new.load, clip == nil, !failed, !tooLong {
            open()
        } else if !new.load {
            drop()
        }
        playOrPause()
        decide()
    }

    /// Lets go of the video. A download that isn't finished stops.
    func close() {
        wish = Wish()
        next?.cancel()
        stalling?.cancel()
        stalling = nil
        isStalled = false
        drop()
    }

    // MARK: - The video

    /// Opens the first address from here on that can be opened.
    private func open() {
        drop()
        failed = false
        while address < video.variants.count {
            if let clip = store.clip(video.variants[address], saving: saves) { return start(clip) }
            address += 1
        }
        failed = true
    }

    private func start(_ clip: BiteClip) {
        let item = AVPlayerItem(asset: clip.asset)
        self.clip = clip
        self.item = item
        hadIndex = clip.index == .here
        itemWatches = [
            item.observe(\.status) { [weak self] item, _ in
                Task { @MainActor [weak self] in self?.itemChanged(item) }
            },
            item.observe(\.presentationSize) { [weak self] item, _ in
                Task { @MainActor [weak self] in self?.sizeChanged(item) }
            },
        ]
        notices = [
            observe(AVPlayerItem.didPlayToEndTimeNotification, of: item) { $0.again() },
            observe(AVPlayerItem.failedToPlayToEndTimeNotification, of: item) { $0.lost(item) },
        ]
        player.replaceCurrentItem(with: item)
        if resumeAt > .zero { player.seek(to: resumeAt, toleranceBefore: .zero, toleranceAfter: .zero) }
        ScreenKeepAwake.track(player)
        // A video this phone can't decode never fails by itself.
        Task { [weak self] in
            if (try? await clip.asset.load(.isPlayable)) == false { self?.lost(item) }
        }
    }

    private func observe(
        _ name: Notification.Name, of item: AVPlayerItem, _ then: @escaping @MainActor (BitePlayer) -> Void
    ) -> any NSObjectProtocol {
        NotificationCenter.default.addObserver(forName: name, object: item, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated {
                if let self { then(self) }
            }
        }
    }

    private func drop() {
        dropItem()
        clip?.cancel()
        clip = nil
    }

    /// The download goes on.
    private func dropItem() {
        reopening?.cancel()
        reopening = nil
        itemWatches = []
        notices.forEach(NotificationCenter.default.removeObserver)
        notices = []
        ScreenKeepAwake.untrack(player)
        item = nil
        isReady = false
        if player.currentItem != nil { player.replaceCurrentItem(with: nil) }
    }

    private func itemChanged(_ changed: AVPlayerItem) {
        guard changed === item else { return }
        switch changed.status {
        case .failed:
            lost(changed)
        case .readyToPlay:
            isReady = true
            // It can still load just after it was given up on.
            failed = false
            // Many events don't say how long the video is.
            tooLong = BiteRules.tooLong(changed.duration.seconds)
            playOrPause()
            decide()
        default: break
        }
    }

    private func sizeChanged(_ changed: AVPlayerItem) {
        let new = changed.presentationSize
        if changed === item, new.width > 0, new.height > 0, new != size { size = new }
    }

    /// This address can't be played, or can't go on.
    private func lost(_ broken: AVPlayerItem) {
        guard broken === item else { return }
        if let clip, !isReady, !hadIndex, clip.index != .never { return openWhenTheIndexIsHere(clip) }
        if address < video.variants.count { store.discard(video.variants[address]) }
        let at = player.currentTime()
        if at.isNumeric, at > resumeAt { resumeAt = at }
        let isFull = saves && clip?.couldntSave == true
        drop()
        if isFull {
            saves = false
            open()
        } else if address + 1 < video.variants.count {
            address += 1
            open()
        } else {
            failed = true
        }
        playOrPause()
        decide()
    }

    /// The system waits about 18 seconds for the index and then calls the clip broken, also while
    /// the download goes well. So the clip is opened once more, when its index has come.
    private func openWhenTheIndexIsHere(_ clip: BiteClip) {
        dropItem()
        reopening = Task { [weak self, timing] in
            while clip.index == .coming {
                try? await Task.sleep(for: .seconds(timing.look))
                if Task.isCancelled { return }
            }
            guard let self, self.clip === clip else { return }
            clip.renew()
            start(clip)
            playOrPause()
            decide()
        }
        playOrPause()
        decide()
    }

    private func openAgain() {
        address = 0
        open()
        playOrPause()
        decide()
    }

    /// Back to the start. The video is on the phone, so nothing is downloaded for this.
    private func again() {
        player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero)
        playOrPause()
    }

    // MARK: - Playing

    private var shouldPlay: Bool { wish.active && wish.play && !tooLong }

    private func playOrPause() {
        if shouldPlay, item != nil { player.play() } else { player.pause() }
        checkStall()
    }

    private func playerChanged() {
        let now = player.timeControlStatus == .playing
        if now != isPlaying { isPlaying = now }
        if now {
            played = true
            resumeAt = .zero
        }
        checkStall()
    }

    /// After a phone call or something like it. The system pauses the player, and says when it's over.
    func resume() { playOrPause() }

    private func checkStall() {
        let waiting = shouldPlay && (!isReady || player.timeControlStatus == .waitingToPlayAtSpecifiedRate)
        guard waiting else {
            stalling?.cancel()
            stalling = nil
            if isStalled { isStalled = false }
            return
        }
        guard stalling == nil else { return }
        stalling = Task { [weak self, timing] in
            try? await Task.sleep(for: .seconds(timing.stall))
            if !Task.isCancelled { self?.isStalled = true }
        }
    }

    // MARK: - When it doesn't work

    /// What happens next for a clip that failed, or hasn't loaded yet.
    private func decide() {
        next?.cancel()
        next = nil
        if tooLong { return skip() }
        guard failed else {
            if shouldPlay, wish.online, !isReady { giveUpWhenNothingArrives() }
            return
        }
        if !wish.online {
            failedOffline = true
        } else if failedOffline {
            failedOffline = false
            if wish.load { openAgain() }
        } else if !wish.active || !wish.load {
            // The next clip waits its turn: a lost connection mustn't empty the list unseen.
        } else if played {
            after(timing.retry) { $0.openAgain() }
        } else {
            after(timing.offlineNotice) { $0.skip() }
        }
    }

    private func after(_ seconds: TimeInterval, _ then: @escaping @MainActor (BitePlayer) -> Void) {
        next = Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            if !Task.isCancelled, let self { then(self) }
        }
    }

    private func giveUpWhenNothingArrives() {
        let before = clip?.received ?? 0
        after(timing.giveUp) { player in
            if player.clip.map({ $0.received > before }) == true {
                // Slow, but it's coming.
                player.decide()
            } else {
                player.failed = true
                player.decide()
            }
        }
    }

    @ObservationIgnored private var skipped = false

    private func skip() {
        guard !skipped else { return }
        skipped = true
        onSkip()
    }
}
