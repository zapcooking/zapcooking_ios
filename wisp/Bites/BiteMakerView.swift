import AVFoundation
import CoreTransferable
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Record a Bite or choose a video, and watch it before it's posted. Only this opens the camera and the microphone,
/// and both are off once it's gone.
struct BiteMakerView: View {
    let keypair: Keypair
    @State private var maker: BiteMaker
    @State private var isLeaving = false
    @State private var isStuck = false
    @Environment(\.dismiss) private var dismiss

    /// The app's own look. Everything here is dark, but the recipe sheet has the app's colors.
    @Environment(\.colorScheme) private var appLook

    init(keypair: Keypair) {
        self.keypair = keypair
        _maker = State(wrappedValue: BiteMaker(owner: keypair.pubkey, folder: BiteShots.folder(for: keypair.pubkey)))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            switch maker.screen {
            case .opening:
                ProgressView().tint(.white).controlSize(.large).accessibilityLabel(BitesText.loading)
            case .unread:
                BiteNotice(BitesText.unread) {
                    Button(BitesText.tryAgain) { Task { await maker.open() } }.buttonStyle(.borderedProminent)
                    if maker.canDiscardUnread {
                        Button(BitesText.discard, role: .destructive) { isStuck = !maker.discardUnread() }.buttonStyle(.bordered).tint(.red)
                    }
                    Button(BitesText.close) { dismiss() }.buttonStyle(.bordered)
                }
            case .camera:
                if let camera = maker.camera { BiteCameraView(maker: maker, camera: camera, close: leave) }
            case .preview:
                BitePreviewView(maker: maker, pubkey: keypair.pubkey, appLook: appLook, post: post)
            }
        }
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .statusBarHidden()
        .task { await maker.open() }
        // The film is upright only, so turning the phone may not turn the picture.
        .onAppear { ScreenTurn.keepUpright(true) }
        .onChange(of: maker.live?.event.id) {
            guard let live = maker.live else { return }
            BitePosting.shared.showLive(live.event, everywhere: live.everywhere)
            Task { await leaveNow() }
        }
        .alert(BitesText.keepTitle, isPresented: $isLeaving) {
            Button(BitesText.saveDraft) { Task { await leaveNow() } }
            Button(BitesText.discard, role: .destructive) {
                Task { if await maker.discard() { await leaveNow() } else { isStuck = true } }
            }
            Button(BitesText.cancel, role: .cancel) {}
        }
        .alert(BitesText.notDiscarded, isPresented: $isStuck) { Button(BitesText.ok) {} }
        // Also when something else took it away, such as another account.
        .onDisappear {
            ScreenTurn.keepUpright(false)
            Task { await turnOff() }
        }
    }

    /// The camera first: the clip behind this plays again as soon as this starts to go.
    private func leaveNow() async {
        await turnOff()
        dismiss()
    }

    private func turnOff() async {
        guard await maker.close() else { return }
        // As the clips behind this had it.
        if BitesSound.shared.muted { MediaAudioSession.activateMixed() } else { MediaAudioSession.activateExclusive() }
    }

    private func post() {
        if maker.post({ BitePosting.shared.start($0, file: $1, by: keypair) }) { Task { await leaveNow() } }
    }

    private func leave() {
        Task {
            await maker.endShot()
            if maker.hasSomething { isLeaving = true } else { await leaveNow() }
        }
    }
}

private struct BiteNotice<Buttons: View>: View {
    let text: String
    @ViewBuilder let buttons: Buttons

    init(_ text: String, @ViewBuilder buttons: () -> Buttons) {
        self.text = text
        self.buttons = buttons()
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                Text(text)
                buttons
            }
            .multilineTextAlignment(.center)
            .tint(Color.wispPrimary)
            .padding(24)
            .frame(maxWidth: 420)
        }
        .scrollBounceBehavior(.basedOnSize)
        .defaultScrollAnchor(.center)
    }
}

// MARK: - The camera

private struct BiteCameraView: View {
    let maker: BiteMaker
    let camera: BiteCamera
    let close: () -> Void

    @State private var isChoosing = false
    @State private var chosen: PhotosPickerItem?
    @Environment(\.scenePhase) private var phase
    @Environment(\.openURL) private var openURL

    private var isWorking: Bool { camera.state == .ready || camera.state == .starting || camera.state == .off }

    var body: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                BiteButton(icon: "xmark", label: BitesText.close, action: close)
                BiteTimeBar(shots: camera.shots, recorded: camera.recorded, isDeleting: maker.isDeleting)
            }
            ZStack {
                BiteCameraPreview(layer: camera.preview)
                    .aspectRatio(9 / 16, contentMode: .fit)
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                    .accessibilityHidden(true)
                    .overlay(alignment: .top) { notes }
                // Away from the screen the camera is taken as well, by the system.
                if phase == .active, let problem { notice(problem) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            controls
        }
        .padding(12)
        .task {
            maker.lookForRoom()
            // Not over the camera's sound. A video in its own small window has stopped already.
            if AudioPlayerStore.shared.isPlaying { AudioPlayerStore.shared.togglePlayPause() }
            await camera.start()
        }
        // Back from Settings, or from another app that had the camera.
        .onChange(of: phase) { _, now in
            guard now == .active else { return }
            maker.lookForRoom()
            if camera.state != .ready { Task { await camera.start() } }
        }
        .onChange(of: camera.isRecording) { _, isRecording in
            if isRecording { CookWakeLock.shared.acquire() } else { CookWakeLock.shared.release() }
            // At the time limit there's nothing more to record.
            if !isRecording, camera.shots.isFull { maker.preview() }
        }
        .onDisappear { if camera.isRecording { CookWakeLock.shared.release() } }
        // The system's own picker: the app sees only what's chosen, and doesn't ask for the library.
        .photosPicker(isPresented: $isChoosing, selection: $chosen, matching: .videos, preferredItemEncoding: .compatible)
        .onChange(of: chosen) { _, item in
            guard let item else { return }
            chosen = nil
            Task { await maker.choose { try await item.loadTransferable(type: BitePick.self)?.file } }
        }
    }

    private var problem: String? {
        switch camera.state {
        case .refused: BitesText.cameraRefused
        case .taken: BitesText.cameraTaken
        case .missing: BitesText.cameraMissing
        case .off, .starting, .ready: nil
        }
    }

    private func notice(_ problem: String) -> some View {
        BiteNotice(problem) {
            if camera.state == .refused {
                Button(BitesText.openSettings) { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
                    .buttonStyle(.borderedProminent)
            } else if camera.state == .taken {
                Button(BitesText.tryAgain) { Task { await camera.start() } }.buttonStyle(.borderedProminent)
            }
        }
    }

    private var notes: some View {
        VStack(spacing: 8) {
            if maker.isPhoneFull { note(BitesText.phoneFull) }
            if camera.lostShot { note(BitesText.lostShot) }
            if maker.isChecking { note(BitesText.checking) }
            if let problem = maker.problem { note(BitesText.text(problem)) }
            if camera.state == .ready, !camera.hasSound { note(BitesText.noSound) }
        }
        .padding(12)
    }

    private func note(_ text: String) -> some View {
        Text(text)
            .font(.subheadline)
            .multilineTextAlignment(.center)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
    }

    private var controls: some View {
        HStack(spacing: 12) {
            Group {
                if camera.shots.shots.isEmpty {
                    tool(BitesText.choose, "photo.on.rectangle") { isChoosing = true }.disabled(!maker.canChoose)
                } else {
                    tool(maker.isDeleting ? BitesText.deleteAgain : BitesText.deleteLast, "delete.left", colour: maker.isDeleting ? .red : .white) { maker.deleteLastShot() }
                }
            }
            .opacity(camera.isRecording ? 0 : 1)
            .disabled(camera.isRecording)
            .accessibilityHidden(camera.isRecording)
            BiteRecordButton(button: maker.button) { maker.startShot() } end: { Task { await maker.endShot() } }
                .opacity(isWorking ? 1 : 0)
                .accessibilityHidden(!isWorking)
            VStack(spacing: 8) {
                if isWorking { tool(BitesText.flip, "arrow.triangle.2.circlepath.camera") { Task { await camera.flip() } }.disabled(!camera.canFlip) }
                if maker.canGoOn { Button(BitesText.next) { maker.preview() }.buttonStyle(.borderedProminent).tint(Color.wispPrimary) }
            }
            .frame(maxWidth: .infinity)
        }
        // More would push the picture off a small phone. VoiceOver reads the names in any case.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    private func tool(_ name: String, _ icon: String, colour: Color = .white, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            VStack(spacing: 4) {
                Image(systemName: icon).font(.system(size: 22, weight: .semibold))
                Text(name).font(.caption).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity, minHeight: 48)
            // Not a tint: the page's white would win.
            .foregroundStyle(colour)
            .contentShape(Rectangle())
        }
        .buttonStyle(BiteToolStyle())
    }
}

/// A tool that can't be used now is dimmed: with its own colour the system's styles don't do it.
private struct BiteToolStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label.opacity(!isEnabled ? 0.4 : configuration.isPressed ? 0.6 : 1)
    }
}

private struct BiteRecordButton: View {
    let button: BitePress.Button
    let start: () -> Void
    let end: () -> Void

    @State private var press = BitePress()
    @GestureState private var isDown = false
    private var isRecording: Bool { button == .recording }

    var body: some View {
        ZStack {
            Circle().stroke(.white, lineWidth: 5)
            RoundedRectangle(cornerRadius: isRecording ? 8 : 34).fill(.red).padding(isRecording ? 24 : 7)
        }
        .frame(width: 82, height: 82)
        .opacity(button == .waiting ? 0.4 : 1)
        .contentShape(Circle())
        .gesture(DragGesture(minimumDistance: 0)
            .updating($isDown) { _, isDown, _ in isDown = true }
            // Not by `isDown`: after a very quick tap that changes only once the finger is up again.
            .onChanged { _ in act(press.down(at: .now, button)) }
            .onEnded { _ in act(press.up(at: .now)) })
        .onChange(of: isDown) { _, isDown in
            // Not up: taken away. After an ordinary end there's nothing left to do.
            if !isDown { act(press.lost()) }
        }
        // The finger may have been down since before the last shot was saved.
        .onChange(of: button) { _, button in if button == .ready { act(press.ready()) } }
        .accessibilityElement()
        .accessibilityLabel(isRecording ? BitesText.stopRecording : BitesText.record)
        .accessibilityAddTraits([.isButton, .startsMediaSession])
        .accessibilityAction { if isRecording { end() } else if button == .ready { start() } }
    }

    private func act(_ act: BitePress.Act?) {
        switch act {
        case .start: start()
        case .end: end()
        case nil: break
        }
    }
}

/// How much of the 15 seconds is used, and where each shot ends.
private struct BiteTimeBar: View {
    let shots: BiteShots
    let recorded: Double
    let isDeleting: Bool

    private var seconds: Double { min(BiteShots.longest, shots.seconds + recorded) }

    var body: some View {
        HStack(spacing: 8) {
            GeometryReader { space in
                let width = space.size.width
                let ends = shots.ends
                ZStack(alignment: .leading) {
                    Color.white.opacity(0.3)
                    Color.wispPrimary.frame(width: width * seconds / BiteShots.longest)
                    if isDeleting, let end = ends.last {
                        let begin = ends.dropLast().last ?? 0
                        Color.red.frame(width: width * (end - begin)).offset(x: width * begin)
                    }
                    ForEach(Array(ends.enumerated()), id: \.offset) { _, end in
                        Color.white.frame(width: 2).offset(x: max(0, width * end - 2))
                    }
                }
                .clipShape(Capsule())
            }
            .frame(height: 8)
            Text("\(Int(seconds))s").font(.subheadline.monospacedDigit())
        }
        .accessibilityElement()
        .accessibilityLabel(BitesText.recorded)
        .accessibilityValue(BitesText.seconds(Int(seconds)))
    }
}

private struct BiteCameraPreview: UIViewRepresentable {
    let layer: AVCaptureVideoPreviewLayer

    final class Host: UIView {
        override func layoutSubviews() {
            super.layoutSubviews()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            layer.sublayers?.forEach { $0.frame = bounds }
            CATransaction.commit()
        }
    }

    func makeUIView(context _: Context) -> Host {
        let view = Host()
        view.isUserInteractionEnabled = false
        view.layer.addSublayer(layer)
        return view
    }

    func updateUIView(_: Host, context _: Context) {}
}

// MARK: - The finished clip

/// A copy of the chosen video, for the app to keep or delete.
private nonisolated struct BitePick: Transferable {
    let file: URL

    static var transferRepresentation: some TransferRepresentation {
        FileRepresentation(importedContentType: .movie) { received in
            // The one it's given is only there for now.
            let copy = URL.temporaryDirectory.appendingPathComponent("bite-\(UUID().uuidString)").appendingPathExtension(received.file.pathExtension)
            try FileManager.default.copyItem(at: received.file, to: copy)
            return BitePick(file: copy)
        }
    }
}

private struct BitePreviewView: View {
    let maker: BiteMaker
    let pubkey: String
    let appLook: ColorScheme
    let post: () -> Void

    /// Post is where the record button was. A tap meant for the camera may not post anything.
    @State private var isSettled = false
    @State private var isWriting = false
    /// The caption as it is in its box.
    @State private var written = ""
    @State private var isPicking = false
    @FocusState private var isTyping: Bool
    @State private var loop: Loop?
    @State private var muted = false
    @Environment(\.scenePhase) private var phase
    @Environment(\.dynamicTypeSize) private var textSize

    /// Keeps the looper alive with its player.
    private final class Loop {
        let player = AVQueuePlayer()
        private let looper: AVPlayerLooper

        init(_ file: URL) { looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(url: file)) }
    }

    var body: some View {
        ZStack {
            switch maker.clip {
            case .making:
                VStack(spacing: 16) {
                    ProgressView().tint(.white).controlSize(.large).accessibilityHidden(true)
                    Text(maker.isSlow ? BitesText.stillMaking : BitesText.making).multilineTextAlignment(.center)
                }
                .padding(24)
            case .failed:
                BiteNotice(BitesText.notMade) {
                    Button(BitesText.tryAgain) { maker.make() }.buttonStyle(.borderedProminent)
                }
            case .ready:
                if let loop {
                    BiteLayer(player: loop.player, fills: false) { _ in }
                        .accessibilityElement()
                        .accessibilityLabel(BitesText.video)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(Rectangle())
        .onTapGesture { isTyping = false }
        .ignoresSafeArea(.keyboard)
        .overlay(alignment: .bottom) { if case .ready = maker.clip { details } }
        .overlay(alignment: .top) {
            HStack {
                BiteButton(icon: "chevron.left", label: BitesText.back) { maker.back() }
                Spacer()
                if loop != nil {
                    BiteButton(icon: muted ? "speaker.slash.fill" : "speaker.wave.2.fill", label: muted ? BitesText.soundOn : BitesText.soundOff) {
                        muted.toggle()
                    }
                }
            }
            .padding(12)
        }
        .onChange(of: maker.clip, initial: true) { _, clip in show(clip) }
        .onChange(of: muted) { loop?.player.isMuted = muted }
        .onChange(of: phase) { _, now in if now == .active { play() } else { loop?.player.pause() } }
        .task { await maker.camera?.stop(); play() }
        .task(id: maker.clip) {
            isSettled = false
            guard case .ready = maker.clip, (try? await Task.sleep(for: .milliseconds(700))) != nil else { return }
            isSettled = true
        }
        .onDisappear { drop() }
        .sheet(isPresented: $isPicking) { picker }
    }

    /// All of it is optional.
    private var details: some View {
        // Large text and the keyboard together leave little room. Some of the video has to stay in
        // reach, because a tap on it closes the keyboard.
        let isTight = textSize.isAccessibilitySize
        return VStack(alignment: .leading, spacing: 12) {
            if maker.isUnsaved, !(isTight && isTyping) {
                Text(BitesText.unsaved).padding(12).background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
            }
            if isWriting || !maker.draft.caption.isEmpty {
                TextField(BitesText.addCaption, text: $written, axis: .vertical)
                    .lineLimit(1...(isTight ? 2 : 4))
                    .focused($isTyping)
                    .padding(12)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
                    .accessibilityLabel(BitesText.caption)
                    // What's over the limit goes from the box at once, not when the keyboard closes.
                    .onChange(of: written) {
                        guard written != maker.draft.caption else { return }
                        maker.setCaption(written)
                        if written != maker.draft.caption { written = maker.draft.caption }
                    }
                    .onAppear {
                        written = maker.draft.caption
                        // It stays when the caption is made empty.
                        isWriting = true
                        if maker.draft.caption.isEmpty { isTyping = true }
                    }
            } else {
                chip(BitesText.addCaption, "textformat") { isWriting = true }
            }
            if let recipe = maker.draft.recipe {
                HStack(spacing: 0) {
                    Label(recipe.title, systemImage: "fork.knife").lineLimit(1).padding(.leading, 14)
                    Button { maker.setRecipe(nil) } label: { Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle()) }
                        .accessibilityLabel(BitesText.removeRecipe)
                }
                .background(.black.opacity(0.75), in: Capsule())
            } else {
                chip(BitesText.linkRecipe, "fork.knife") { isPicking = true }
            }
            Button(action: post) { Text(BitesText.post).frame(maxWidth: .infinity) }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)
                .tint(Color.wispPrimary)
        }
        .font(.subheadline.weight(.semibold))
        .buttonStyle(.plain)
        .disabled(!isSettled)
        .padding(12)
    }

    private func chip(_ name: String, _ icon: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) {
            Label(name, systemImage: icon)
                .padding(.horizontal, 14)
                .frame(minHeight: 44)
                .background(.black.opacity(0.75), in: Capsule())
                .contentShape(Capsule())
        }
    }

    private var picker: some View {
        NavigationStack {
            RecipePickerView(pubkey: pubkey, canPick: true, recipes: .shared, bookmarks: .shared, onPick: { recipe in
                isPicking = false
                // The only kind a Bite can link.
                if recipe.address.hasPrefix("30023:") { maker.setRecipe(.init(address: recipe.address, title: recipe.title)) }
            })
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button(BitesText.cancel) { isPicking = false } } }
        }
        .environment(\.colorScheme, appLook)
        .foregroundStyle(Color.primary)
    }

    private func show(_ clip: BiteMaker.Clip) {
        drop()
        guard case .ready(let file) = clip else { return }
        let new = Loop(file)
        new.player.isMuted = muted
        loop = new
        ScreenKeepAwake.track(new.player)
        play()
    }

    /// Only once the camera has given the sound back.
    private func play() {
        guard let loop, maker.camera?.state == .off, phase == .active else { return }
        MediaAudioSession.activateExclusive()
        loop.player.play()
    }

    private func drop() {
        guard let loop else { return }
        loop.player.pause()
        ScreenKeepAwake.untrack(loop.player)
        self.loop = nil
    }
}

/// The words for making a Bite. All of it needs Seth's yes in a test build.
extension BitesText {
    static let make = "Post a Bite"
    static let finish = "Finish your Bite"
    static let close = "Close"
    static let record = "Record"
    static let stopRecording = "Stop recording"
    static let recorded = "Recorded"
    static func seconds(_ count: Int) -> String { "\(count) \(count == 1 ? "second" : "seconds")" }
    static let deleteLast = "Delete last shot"
    static let deleteAgain = "Tap again to delete"
    static let flip = "Flip camera"
    static let next = "Next"
    static let openSettings = "Open Settings"
    static let cameraRefused = "Zap Cooking can't use your camera. Allow it in Settings, or choose a video."
    static let cameraTaken = "Another app is using your camera. Close it and try again."
    static let cameraMissing = "You can't record a Bite here."
    static let noSound = "No sound: the microphone is off."
    static let phoneFull = "Your phone is almost full. Free up some space to record a Bite."
    static let lostShot = "That shot didn't record. Try again."
    static let making = "Getting your Bite ready..."
    static let stillMaking = "Still getting your Bite ready. Keep this page open."
    static let notMade = "We couldn't put your shots together. They're still here."
    static let unread = "We couldn't open your saved Bite. It may still be on this phone."
    static let keepTitle = "Keep this Bite?"
    static let saveDraft = "Save draft"
    static let discard = "Discard"
    static let choose = "Choose a video"
    static let checking = "Checking your video..."
    static let caption = "Caption"
    static let addCaption = "Add a caption"
    static let linkRecipe = "Link a recipe"
    static let removeRecipe = "Remove recipe"
    static let post = "Post"
    static let unsaved = "Your last change isn't saved on this phone. Post your Bite before you leave."
    static func text(_ problem: BiteUpload.Problem) -> String {
        switch problem {
        case .notTaken: "Your media server didn't accept the video. Your Bite is saved. Try again."
        case .missing: "Your video isn't on this device anymore. Record or choose another one."
        case .unopened: "We couldn't open that video. Try another one."
        case .type: "Bites can be MP4 or MOV videos. Try another one."
        case .size: "Bites can be up to 50 MB. Try a smaller video."
        case .length: "Bites can be up to 60 seconds. Try a shorter video."
        case .unreadable: "We couldn't read how long this video is. Try another one."
        case .location: VideoLocationCleaner.Uncleanable.message
        }
    }
    static let notDiscarded = "We couldn't delete this Bite from your phone. Try again."
}
