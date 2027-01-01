import AVFoundation
import SwiftUI

struct BitesRoute: Hashable {}

extension View {
    /// `inFront`: whether the tab with this stack is what the cook sees.
    func bitesNavigation(keypair: Keypair, inFront: Bool, path: Binding<NavigationPath>) -> some View {
        navigationDestination(for: BitesRoute.self) { _ in BitesView(keypair: keypair, inFront: inFront, path: path) }
    }
}

/// Short cooking videos, one at a time. Swipe up for the next one.
///
/// Off until `FeatureFlags.bitesEnabled`. It's pushed on a tab's stack, so profiles, recipes
/// and the report sheet open as they do from the feed.
struct BitesView: View {
    let keypair: Keypair
    /// False while the app shows something else on top: another tab, or the drawer.
    let inFront: Bool
    @Binding var path: NavigationPath

    @State private var model: BitesModel
    @State private var connection = BitesConnection()
    /// The clip on screen by its id, or `end`. The list can change around it.
    @State private var at: String?
    @State private var isShowing = false
    /// The share sheet is up. It opens inside the app, so nothing else here says so.
    @State private var sharing = false
    @State private var making = false
    /// Shots that weren't posted yet.
    @State private var waiting = false
    @State private var isTooSoon = false
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase

    private static let end = "end"

    init(keypair: Keypair, inFront: Bool, path: Binding<NavigationPath>, model: BitesModel? = nil) {
        self.keypair = keypair
        self.inFront = inFront
        _path = path
        _model = State(wrappedValue: model ?? BitesModel())
    }

    private var page: Int { page(in: model.bites.map(\.id)) }

    private func page(in ids: [String]) -> Int {
        guard let at else { return 0 }
        return ids.firstIndex(of: at) ?? ids.count
    }

    private var onScreen: Bool {
        isShowing && inFront && !sharing && !making && !BiteDelete.shared.isOpen && phase == .active && ReportPresenter.shared.target == nil
    }

    var body: some View {
        let bites = model.bites
        let page = page
        ScrollView(.vertical) {
            LazyVStack(spacing: 0) {
                ForEach(Array(bites.enumerated()), id: \.element.id) { index, bite in
                    BiteCard(
                        bite: bite,
                        keypair: keypair,
                        load: BitesList.loads(index, page: page, showing: isShowing),
                        active: index == page && onScreen,
                        online: connection.online,
                        model: model,
                        path: $path,
                        sharing: $sharing
                    )
                    .containerRelativeFrame([.horizontal, .vertical])
                    .id(bite.id)
                }
                endPage
                    .containerRelativeFrame([.horizontal, .vertical])
                    .id(Self.end)
            }
            .scrollTargetLayout()
        }
        .scrollTargetBehavior(.paging)
        .scrollPosition(id: $at)
        .scrollIndicators(.hidden)
        // The clip before this one would show behind the clock.
        .clipped()
        // Not behind the clock: that's dark text in the light theme.
        .background(.black, ignoresSafeAreaEdges: [.horizontal, .bottom])
        .overlay(alignment: .topLeading) { topBar }
        .background(Color.wispBackground)
        .toolbar(.hidden, for: .navigationBar)
        .fullScreenCover(isPresented: $making) {
            lookForDraft()
        } content: {
            BiteMakerView(keypair: keypair)
        }
        .alert(BitesText.stillPosting, isPresented: $isTooSoon) { Button(BitesText.ok) {} }
        .onChange(of: BitePosting.shared.isBusy) { lookForDraft() }
        .task { await connection.watch() }
        .task { await model.open() }
        .onAppear {
            isShowing = true
            sharing = false
            lookForDraft()
            // A video in its own small window would talk over this one.
            VideoPiPCoordinator.shared.activePlayer?.pause()
        }
        .onDisappear { isShowing = false }
        .onChange(of: bites.map(\.id)) { before, now in
            if let at, at != Self.end, now.contains(at) { return }
            let next = BitesList.pageAfter(before, now, from: min(self.page(in: before), before.count))
            at = next < now.count ? now[next] : Self.end
        }
        .onChange(of: page, initial: true) { _, page in model.showing(page) }
        .onChange(of: connection.online) { _, online in
            if online, model.ended, !model.answered, model.bites.isEmpty { model.load() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .contentHidden)) { _ in model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .safetyFilterChanged)) { _ in model.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: .eventDeletionRecorded)) { _ in model.refresh() }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            BiteButton(icon: "chevron.left", label: BitesText.back) { dismiss() }
            if !connection.online {
                Text(BitesText.offline)
                    .font(.subheadline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 12))
            }
            Spacer(minLength: 0)
            if !keypair.isWatchOnly {
                BiteButton(icon: "camera.fill", label: waiting ? BitesText.finish : BitesText.make, action: make)
                    .overlay(alignment: .topTrailing) {
                        if waiting { Circle().fill(Color.wispPrimary).frame(width: 14, height: 14).allowsHitTesting(false) }
                    }
            }
        }
        .padding(12)
    }

    private func make() {
        guard !BitePosting.shared.isBusy else { return isTooSoon = true }
        // It would take the draft of the deleted Bite with it, or give it a new address.
        guard !BiteDelete.shared.isOpen else { return }
        // From here on the draft is this screen's.
        BitePosting.shared.release()
        making = true
    }

    /// One that's being posted isn't waiting for anything.
    private func lookForDraft() {
        waiting = !BitePosting.shared.isBusy && BiteShots.isWaiting(in: BiteShots.folder(for: keypair.pubkey))
    }

    /// After the last clip.
    private var endPage: some View {
        // Clips can come from relays that never finished answering. Then it did load.
        let failed = model.ended && !model.answered && !model.found
        return VStack(spacing: 16) {
            if failed {
                Text(BitesText.failed)
                Button(BitesText.tryAgain) { model.load() }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
            } else if model.ended {
                Text(model.found ? BitesText.end : BitesText.empty)
            } else if connection.online || !model.bites.isEmpty {
                ProgressView().tint(.white).controlSize(.large)
            }
        }
        .foregroundStyle(.white)
        .multilineTextAlignment(.center)
        .padding(24)
    }
}

private struct BiteCard: View {
    let bite: Bite
    let keypair: Keypair
    let load: Bool
    let active: Bool
    let online: Bool
    let model: BitesModel
    @Binding var path: NavigationPath
    @Binding var sharing: Bool

    @State private var recipe: BiteRecipe?
    @State private var profile: ProfileData?
    @State private var low = false

    private var event: NostrEvent { bite.event }
    private var name: String { profile?.displayString ?? Nip19.shortNpub(hex: event.pubkey) }

    var body: some View {
        let title = BitesList.title(event)
        ZStack(alignment: .bottom) {
            Color.black
            if load, let video = BiteVideo(event) {
                BiteClipView(video, active: active, muted: BitesSound.shared.muted, online: online) { model.skip(bite.id) }
                    .id(event.id)
                    .accessibilityLabel(title.isEmpty ? BitesText.videoBy(name) : title)
                    .accessibilitySortPriority(3)
            }
            HStack(alignment: .bottom, spacing: 12) {
                words(title).frame(maxWidth: .infinity, alignment: .leading)
                // Beside each other when a phone on its side leaves little height.
                let layout = low ? AnyLayout(HStackLayout(spacing: 12)) : AnyLayout(VStackLayout(spacing: 12))
                layout { buttons(title) }
                    // All the words first, then all the buttons.
                    .accessibilityElement(children: .contain)
                    .accessibilitySortPriority(1)
            }
            .padding(.horizontal, 14)
            .padding(.top, low ? 24 : 64)
            .padding(.bottom, 16)
            .background(LinearGradient(
                stops: [.init(color: .clear, location: 0), .init(color: .black.opacity(0.6), location: 0.3), .init(color: .black.opacity(0.8), location: 1)],
                startPoint: .top, endPoint: .bottom
            ).allowsHitTesting(false))
        }
        .onGeometryChange(for: Bool.self) { $0.size.height < 480 } action: { low = $0 }
        .accessibilityElement(children: .contain)
        .task(id: event.pubkey) {
            profile = ProfileRepository.shared.get(event.pubkey)
            if profile == nil { profile = await ProfileRepository.shared.ensure([event.pubkey])[event.pubkey] }
        }
        .task(id: active) {
            if active, recipe == nil { recipe = await model.recipe(of: event) }
        }
    }

    private func words(_ title: String) -> some View {
        let caption = event.content.trimmingCharacters(in: .whitespacesAndNewlines)
        let heading = BiteRules.titleToShow(title, caption: caption)
        return VStack(alignment: .leading, spacing: 8) {
            Button { path.append(ProfileRoute(pubkey: event.pubkey)) } label: {
                HStack(spacing: 8) {
                    CachedAvatarView(url: profile?.picture, size: 36)
                    Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
                }
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(name)
            if !heading.isEmpty { Text(heading).font(.headline).lineLimit(low ? 1 : 3) }
            if !caption.isEmpty { BiteCaption(text: caption, active: active, lines: low ? 1 : 2, openHeight: low ? 120 : 260) }
            if let recipe {
                Button { path.append(RecipeRoute(author: recipe.author, dTag: recipe.dTag)) } label: {
                    Label(BitesText.viewRecipe, systemImage: "fork.knife").frame(minHeight: 30)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .foregroundStyle(.white)
        .accessibilityElement(children: .contain)
        .accessibilitySortPriority(2)
    }

    @ViewBuilder
    private func buttons(_ title: String) -> some View {
        let sound = BitesSound.shared
        BiteButton(
            icon: sound.muted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            label: sound.muted ? BitesText.soundOn : BitesText.soundOff
        ) { sound.muted.toggle() }
        if let url = BitesList.shareUrl(bite) {
            BiteButton(icon: "square.and.arrow.up", label: BitesText.share) {
                sharing = ShareSheetPresenter.present(url: url.absoluteString, message: title) { sharing = false }
            }
        }
        if event.pubkey == keypair.pubkey {
            if BiteDelete.isOffered(event, to: keypair) {
                Menu {
                    Button(role: .destructive) { BiteDelete.shared.open(event, seenOn: bite.relays, by: keypair) } label: {
                        Label(BitesText.delete, systemImage: "trash")
                    }
                } label: { BiteIcon(name: "ellipsis") }
                .accessibilityLabel(BitesText.options)
            }
        } else {
            Menu {
                Button { ReportPresenter.shared.present(BitesList.report(event)) } label: {
                    Label("Report", systemImage: "flag")
                }
                Button(role: .destructive) {
                    MuteRepository.shared.blockUser(event.pubkey, context: .event(id: event.id, kind: event.kind))
                } label: {
                    Label("Block User", systemImage: "person.crop.circle.badge.xmark")
                }
            } label: { BiteIcon(name: "ellipsis") }
            .accessibilityLabel(BitesText.options)
        }
    }
}

/// Two lines, and all of it after a tap on "more".
private struct BiteCaption: View {
    let text: String
    let active: Bool
    let lines: Int
    let openHeight: CGFloat

    @State private var open = false
    @State private var shown: CGFloat = 0
    @State private var whole: CGFloat = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if open {
                ScrollView { Text(text).frame(maxWidth: .infinity, alignment: .leading) }
                    .frame(maxHeight: min(whole, openHeight))
            } else {
                Text(text)
                    .lineLimit(lines)
                    .onGeometryChange(for: CGFloat.self, of: \.size.height) { shown = $0 }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(alignment: .top) {
                        Text(text)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .onGeometryChange(for: CGFloat.self, of: \.size.height) { whole = $0 }
                            .hidden()
                    }
            }
            if open || whole > shown + 1 {
                Button(open ? BitesText.less : BitesText.more) { open.toggle() }
                    .font(.subheadline.weight(.semibold))
                    .buttonStyle(.plain)
                    .frame(minWidth: 44, minHeight: 44, alignment: .leading)
            }
        }
        .font(.subheadline)
        .onChange(of: active) { open = false }
    }
}

struct BiteButton: View {
    let icon: String
    let label: String
    let action: () -> Void

    var body: some View {
        Button(action: action) { BiteIcon(name: icon) }
            .accessibilityLabel(label)
    }
}

struct BiteIcon: View {
    let name: String

    var body: some View {
        Image(systemName: name)
            .font(.system(size: 18, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: 48, height: 48)
            .background(.black.opacity(0.6), in: Circle())
    }
}
