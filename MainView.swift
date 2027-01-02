import SwiftUI

/// Identifiable wrapper so a PiP-restore request can drive a
/// `fullScreenCover(item:)` for re-opening a popped-out video.
private struct PiPVideoRestoreItem: Identifiable {
    let id = UUID()
    let url: String
    let startSeconds: Double
}

struct MainView: View {
    let keypair: Keypair
    let onLogout: () -> Void

    private var isWatchOnly: Bool { NostrKey.isWatchOnly(pubkey: keypair.pubkey) }
    var onSwitchAccount: (Keypair) -> Void = { _ in }
    @State private var viewModel: FeedViewModel
    @State private var messagesVM: MessagesViewModel
    @State private var notificationsVM: NotificationsViewModel
    @State private var groupListVM: GroupListViewModel
    @State private var searchVM: SearchViewModel
    @State private var walletStore: WalletStore
    // The Open-on Interface setting (Feed by default, Recipes a tap away).
    // `.kitchen` is the My Kitchen hub (Concern 3.2). `.feed` is the one
    // feed surface (unified feed PR 2): it renders the OnlyFood list or the
    // general feed by `viewModel.currentKind`.
    @State private var selectedTab: BottomTab
    @State private var feedPath = NavigationPath()
    @State private var recipesPath = NavigationPath()
    /// Hoisted out of `MessagesView` (unified feed PR 6) so Messages, now a
    /// bar tab, pops to root on re-tap through `popToRoot` like every other
    /// tab, and so its navigation state survives leaving the switch-mounted
    /// tab and coming back.
    @State private var messagesPath = NavigationPath()
    @State private var kitchenPath = NavigationPath()
    @State private var placeholderPath = NavigationPath()
    @State private var notificationsPath = NavigationPath()
    @State private var searchPath = NavigationPath()
    /// Per-tab side-channel mirroring the eventIds of any ThreadRoute pushes on
    /// the matching path, in stack order. Lets ThreadView smart-pop back to an
    /// already-visited ancestor instead of pushing a duplicate. Maintained by
    /// ThreadView's `.task` (append) + `.onDisappear` (remove-tail).
    @State private var feedThreadChain: [String] = []
    @State private var recipesThreadChain: [String] = []
    @State private var kitchenThreadChain: [String] = []
    @State private var notificationsThreadChain: [String] = []
    @State private var searchThreadChain: [String] = []
    @State private var recipeFeedVM = RecipeFeedViewModel()
    @State private var onlyfoodFeedVM: OnlyFoodFeedViewModel
    /// Fresh (`FeatureFlags.freshFeedEnabled`). Created with the screen; it
    /// opens nothing until Fresh is the selected kind.
    @State private var freshFeedVM: FreshFeedViewModel
    @State private var drawerOpen = false
    @State private var drawerDragOffset: CGFloat = 0
    @State private var engagementRepo = EngagementRepository.shared
    @State private var showInterfaceSettings = false
    @State private var showKeys = false
    @State private var showCustomEmojis = false
    @State private var showHashtagSets = false
    @State private var showLists = false
    @State private var showPolls = false
    @State private var showMemories = false
    @State private var showCompose = false
    @State private var showRecipeCompose = false
    @State private var showSousChef = false
    @State private var showCheffy = false
    /// App-level router for reply / quote / emoji-reaction composers triggered
    /// from any feed card. Hosted from this view's stable root (see body) so the
    /// composer sheet is never anchored to a recyclable `LazyVStack` row, which
    /// is what caused the rare open/close loop. Injected into the environment so
    /// every card in every tab routes through it.
    @State private var composePresenter = ComposePresenter()
    /// Hosted at the tab root so Report is never anchored to a recyclable
    /// feed / recipe / profile row (same reason `composePresenter` lives here).
    @State private var reportPresenter = ReportPresenter.shared
    @State private var showDraftsScheduled = false
    @State private var showCookingUtilitiesSheet = false
    @State private var cookingTimers = CookingTimerStore.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.theme) private var theme
    /// Drives the Notifications-tab zap burst. Written by the notification
    /// repository when a zap lands while the app is foregrounded.
    @State private var bursts = NotificationBurstStore.shared
    /// Set on `.background`, consumed on the next `.active` — see the
    /// `scenePhase` handler.
    @State private var wasBackgrounded = false
    @State private var showRelayPicker = false
    @State private var showSocialGraph = false
    /// Read in `onlyFoodBody` for the live OnlyFood WoT toggle (§4).
    private var safetyPrefs: SafetyPreferences { SafetyPreferences.shared }
    @State private var showSafety = false
    @State private var showProofOfWork = false
    @State private var showAbout = false
    @State private var showAccount = false
    @State private var showDataRecovery = false
    @State private var showMediaServers = false
    @State private var hashtagSetRepo = HashtagSetRepository.shared
    @Environment(AudioPlayerStore.self) private var audioPlayer
    @Environment(AppSettings.self) private var settings
    @State private var showRelaySettings = false
    @State private var pendingAuthRequest: PendingAuthRequest?
    @State private var feedFabOpacity: Double = 1.0
    /// Written by every `ComposeView` autosave-on-dismiss (new / reply / quote
    /// alike). Watched here and translated into the shared `SuccessToast` so
    /// the pill fires no matter which navigation surface presented the composer.
    @State private var draftToast = DraftSavedToastStore.shared
    /// Set to reopen the composer pointed at an existing draft (populated by
    /// the draft-saved toast tap). Separate from `showCompose` so SwiftUI
    /// mounts a fresh `ComposeView` keyed off the draft's dTag.
    @State private var reopenDraft: Nip37.Draft?
    /// Set when the Share Extension hands off media via `wisp://share` (see
    /// `PendingShareStore` / `wispApp.onOpenURL`). Drives its own
    /// `.sheet(item:)`, separate from `showCompose`, so SwiftUI mounts a
    /// fresh `ComposeView` carrying the hand-off's attachments.
    @State private var pendingShare: PendingShareItem?
    /// Bumped from `popToRoot(.feed)` so the feed `ScrollViewReader` can scroll
    /// to the top anchor. Tap-on-active-tab clears the nav stack first; on a
    /// subsequent tap (when the stack is already empty) it animates to the top.
    @State private var feedScrollToTopTrigger: Int = 0
    /// Tracks whether the feed is parked at the top. While false, live events
    /// are held in the view model's `pendingNewCount` so the new-posts pill
    /// has something to surface. Treats anything within 8pt of zero as "at
    /// top" because rubber-banding can briefly leave the offset slightly
    /// positive even when the user is visually parked at the top.
    @State private var feedAtTop: Bool = true
    /// Stick-to-top (§7), one per body — see `FeedFollowState`. Fed by the
    /// scroll-phase observer each body already has for the FAB and by the
    /// at-top bit of its geometry observer; consulted when the head of the
    /// list changes.
    @State private var onlyFoodFollow = FeedFollowState()
    @State private var generalFollow = FeedFollowState()
    /// Chrome auto-hide, one detector per body (OnlyFood, general, Fresh) — see `FeedBarsAutoHide`.
    /// Each body keeps its own scroll position, so each keeps its own
    /// baseline; both flip the one `viewModel.barsVisible` bit. Reference
    /// types on purpose: the geometry callback advances them every scroll
    /// frame and must not invalidate this body doing so.
    @State private var onlyFoodBarsScroll = FeedBarsScrollDetector()
    @State private var generalBarsScroll = FeedBarsScrollDetector()
    @State private var freshBarsScroll = FeedBarsScrollDetector()
    /// The restore circle is on screen: trails `showsFeedBarsRestore` by the
    /// collapse animation on the way in, follows it at once on the way out.
    @State private var restoreChipShown = false
    @State private var restoreChipGeneration = 0
    /// Android's `prevMode` guard for the picker (§7): re-pin only on an
    /// actual selection, never on first composition or tab re-entry.
    @State private var kindSwitchTracker = FeedKindSwitchTracker()
    /// Bumped by an actual picker selection of a general kind so the general
    /// body lands at the top of its rebuilt list. Separate from
    /// `feedScrollToTopTrigger`, which both bodies observe: OnlyFood must keep
    /// its position across a switch away and back.
    @State private var generalRepinTrigger: Int = 0
    /// A §7 re-pin waiting for the next run loop, per body — `nil` none,
    /// `false` conditional on the follow state at fire time, `true` forced
    /// (the new-posts pill). See `scheduleRepin`.
    @State private var onlyFoodRepinPending: Bool?
    @State private var generalRepinPending: Bool?
    /// Active Picture-in-Picture session, observed so the floating window's
    /// "return to app" button can re-open the live stream / fullscreen video.
    @State private var pipCoordinator = VideoPiPCoordinator.shared
    /// Drives the fullscreen-video restore cover (set when a popped-out feed or
    /// fullscreen video's restore button is tapped).
    @State private var pipRestoreVideo: PiPVideoRestoreItem?

    private let drawerWidth: CGFloat = 320

    var onAddAccount: () -> Void = {}

    init(keypair: Keypair, onLogout: @escaping () -> Void = {}, onSwitchAccount: @escaping (Keypair) -> Void = { _ in }, onAddAccount: @escaping () -> Void = {}) {
        self.keypair = keypair
        self.onLogout = onLogout
        self.onSwitchAccount = onSwitchAccount
        self.onAddAccount = onAddAccount
        _viewModel = State(initialValue: FeedViewModel(keypair: keypair))
        _messagesVM = State(initialValue: MessagesViewModel(keypair: keypair))
        _notificationsVM = State(initialValue: NotificationsViewModel(keypair: keypair))
        _groupListVM = State(initialValue: GroupListViewModel(keypair: keypair))
        _searchVM = State(initialValue: SearchViewModel(keypair: keypair))
        _walletStore = State(initialValue: WalletStore(keypair: keypair))
        _onlyfoodFeedVM = State(initialValue: OnlyFoodFeedViewModel(pubkey: keypair.pubkey))
        #if DEBUG
        _freshFeedVM = State(initialValue: FreshFeedViewModel.screenshotFixture(pubkey: keypair.pubkey)
            ?? FreshFeedViewModel(pubkey: keypair.pubkey))
        #else
        _freshFeedVM = State(initialValue: FreshFeedViewModel(pubkey: keypair.pubkey))
        #endif
        // Read once here, so changing the setting applies on the next launch
        // (or the next login) instead of switching tabs mid-session.
        _selectedTab = State(initialValue: AppSettings.shared.startupScreen == .feed ? .feed : .recipes)
    }

    var body: some View {
        @Bindable var presenter = composePresenter
        return ZStack(alignment: .leading) {
            shellWithCheffyCover

            if drawerOpen {
                Color.black
                    .opacity(0.4)
                    .ignoresSafeArea()
                    .transition(.opacity)
                    .onTapGesture { closeDrawer() }
            }

            drawer
        }
        .background(Color.wispBackground)
        .overlay(SuccessToastOverlay())
        .overlay(PostStatusPillOverlay())
        .overlay(alignment: .top) {
            BitePostingStrip { route in
                selectedTab = .feed
                feedPath.append(route)
            }
        }
        .overlay {
            TimerCompletionOverlay(
                timer: cookingTimers.completion,
                onDismiss: { cookingTimers.dismissCompletion() }
            )
        }
        .onChange(of: scenePhase) { _, phase in
            cookingTimers.handleScenePhase(phase)
            // OnlyFood resume (§3.3): only on a genuine background → active
            // return, not on the launch-time inactive → active transition, so
            // the first load is never followed by an immediate second REQ.
            switch phase {
            case .background:
                wasBackgrounded = true
                freshFeedVM.appDidEnterBackground()
                PlannerSession.shared.appDidEnterBackground()
                GrocerySession.shared.appDidEnterBackground()
            case .active where wasBackgrounded:
                wasBackgrounded = false
                FeedTabRouting.resumeOnlyFoodIfActive(kind: viewModel.currentKind, onlyFood: onlyfoodFeedVM)
                FeedTabRouting.freshDidBecomeActive(fresh: freshFeedVM)
                PlannerSession.shared.appDidBecomeActive()
                GrocerySession.shared.appDidBecomeActive()
                // Coming back from the background re-enters the feed: bars up.
                showFeedBarsOnReentry()
            default:
                break
            }
        }
        .onChange(of: selectedTab) { _, tab in
            // Re-entering the feed tab starts with the bars up, as Android's
            // FeedScreen does on re-composition; the tab stays mounted here,
            // so the reset is explicit. Leaving the feed needs nothing —
            // `bottomBarVisible` shows the tab bar on every other tab.
            if tab == .feed { showFeedBarsOnReentry() }
        }
        .task {
            // Launch janitor first: CFNetworkDownload leftovers stack up in
            // tmp (85 GB / 61k files on a long-lived install). See TmpJanitor.
            // sweepAtLaunch runs the walk on a detached utility task, so the
            // main thread is free while it works.
            _ = await TmpJanitor.sweepAtLaunch()
            await cookingTimers.prepareNotifications()
        }
        #if DEBUG
        .task {
            // `-ThreadHarnessSeed <id> [-ThreadHarnessAuthor <pubkey>]` — the
            // same launch-argument harness pattern as `-ComposerDragHarness`:
            // push the thread screen at launch so relay-driven verification
            // needs no UI driving. No-op without the launch argument.
            if let seed = ThreadHarness.seedEventId {
                try? await Task.sleep(for: .seconds(3))
                selectedTab = .feed
                feedPath.append(ThreadRoute(eventId: seed, authorPubkey: ThreadHarness.authorHint))
            }
            // `-SearchHarness <query> [-SearchHarnessMode <mode>]` — land on
            // the search tab with the query already typed (mode pre-selected
            // so only one relay query fires), for screenshot UI tests.
            if let harnessQuery = SearchHarness.query {
                try? await Task.sleep(for: .seconds(3))
                selectedTab = .search
                if let harnessMode = SearchHarness.mode {
                    searchVM.setMode(harnessMode)
                }
                searchVM.updateQuery(harnessQuery)
            }
        }
        #endif
        .environment(walletStore)
        .environment(composePresenter)
        .onReceive(NotificationCenter.default.publisher(for: .openWalletTab)) { _ in
            // PostCardView posts this when the user tries to zap without
            // a configured wallet and chooses "Set Up Wallet" on the
            // resulting prompt — switch to the wallet tab so they land on
            // the setup UI directly.
            selectedTab = .wallet
        }
        .onReceive(NotificationCenter.default.publisher(for: .openWispChatLink)) { note in
            // RichInlineTextView posts this when the user taps a
            // `wss://host'<groupid>` link in a note. Stash the parsed
            // invite on the shared GroupListViewModel and switch tabs;
            // MessagesView observes `pendingChatDeepLink` and handles
            // the join + push.
            guard let info = note.userInfo,
                  let relay = info["relay"] as? String,
                  let group = info["group"] as? String else { return }
            // Watch-only accounts can't participate in group chat — ignore the
            // deep link rather than landing them on a tab that isn't there.
            if isWatchOnly { return }
            let code = info["code"] as? String
            groupListVM.pendingChatDeepLink = ChatDeepLink(
                relayUrl: relay, groupId: group, code: code
            )
            selectedTab = .messages
        }
        .task {
            GroupListViewModelRegistry.register(groupListVM)

            // Relay logins (NIP-42). Before any relay call, so the first one can log in.
            let activeKeypair = keypair
            RelayLogins.shared.login = RelayLogins.Login(
                pubkey: activeKeypair.pubkey,
                isApproved: { RelaySettingsRepository.isAuthApproved($0, pubkey: activeKeypair.pubkey) },
                sign: { try await Nip42.buildAuthEvent(challenge: $1, relayUrl: $0, keypair: activeKeypair) }
            )
            await RelayConnectionPool.shared.accountChanged(to: activeKeypair.pubkey)

            // Drain pending AUTH challenges into the approval sheet state.
            Task { @MainActor in
                for await req in RelayPool.pendingAuth {
                    if pendingAuthRequest == nil {
                        pendingAuthRequest = req
                    }
                }
            }

            // Safety bootstrap — bind the per-account stores, rebuild the lockless filter
            // snapshot, then kick the off-main work (NSpam warmup, mute sync, optional WoT
            // recompute). All four ingest paths consult the snapshot lockless on every event,
            // so this must run before any subscription opens.
            let privkey32 = Hex.decode(keypair.privkey)
            ReportedContent.shared.bind(activePubkey: keypair.pubkey)
            // A new account session re-reads its Fresh last-visit mark.
            FreshLastVisit.shared.resetSession()
            MuteRepository.shared.bind(
                activePubkey: keypair.pubkey,
                privkey32: privkey32,
                keypair: keypair
            )
            SafetyPreferences.shared.bind(activePubkey: keypair.pubkey)
            PrivateInteractionStore.shared.bind(activePubkey: keypair.pubkey)
            // Before anything is shown from this phone or asked from a relay by id: a private
            // reply saved by an account that logged out since has no mark left.
            await PrivateInteractionStore.shared.readSavedPosts()
            await ExtendedNetworkRepository.shared.bind(activePubkey: keypair.pubkey)
            await SafetyFilter.shared.rebuildSnapshot()
            Task.detached { try? await SpamScorer.shared.warmUp() }
            // Background fetcher for kind-0 profiles whose pubkey we've seen
            // but haven't cached. Hooks into EventPersistQueue, EngagementRepository,
            // and individual VMs (which call observe / observePubkeys); also runs
            // a periodic sweep over registered event sources at 3s/8s/15s/120s.
            MissingProfileWatcher.shared.start(activePubkey: keypair.pubkey)
            if Signer.canSign(keypair) {
                MuteRepository.shared.startSync(keypair: keypair)
            }
            Task.detached(priority: .utility) {
                guard await SafetyPreferences.shared.wotFilterEnabled,
                      await ExtendedNetworkRepository.shared.isStale() else { return }
                // With WoT enabled the filter is FAIL-CLOSED: an empty/corrupt
                // cached network hides all non-exempt content until a recompute
                // lands. Retry with backoff (launch offline, flaky relays)
                // rather than staying dark until the next cold launch. A
                // stale-but-populated network keeps filtering on the cached set
                // after one freshen attempt — only the empty case retries.
                // Deliberately NO auto-disable on failure: the user opted into
                // a filter that gates graphic content; failing open without
                // consent is worse than a temporarily empty feed.
                for attempt in 0..<3 {
                    await ExtendedNetworkRepository.shared.recompute()
                    let summary = await ExtendedNetworkRepository.shared.summary()
                    if summary.qualifiedCount > 0 { return }
                    if attempt < 2 {
                        try? await Task.sleep(for: .seconds(20 * (attempt + 1)))
                    }
                }
            }

            // Run all VM startups concurrently — sequential awaits made notifications wait
            // ~5-8s for feed + messages to finish their relay round trips before even opening
            // a single websocket of their own.
            //
            // What they ask relays for stays this account's, also after a switch.
            await RelayRequest.$account.withValue(keypair.pubkey) {
                async let feed: Void = viewModel.start()
                async let messages: Void = messagesVM.start()
                async let notifications: Void = notificationsVM.start()
                async let groups: Void = groupListVM.start()
                async let emoji: Void = EmojiRepository.shared.refresh(for: keypair.pubkey)
                async let hashtagSets: Void = HashtagSetRepository.shared.bootstrap(keypair: keypair)
                async let peopleLists: Void = PeopleListRepository.shared.bootstrap(keypair: keypair)
                async let noteLists: Void = NoteListRepository.shared.bootstrap(keypair: keypair)
                async let relaySettings: Void = RelaySettingsRepository.shared.bootstrap(keypair: keypair)
                // Pre-warm the wallet at app start so the wallet tab opens with live data
                // instead of waiting for the user to land on it before kicking off the
                // 3-8s Spark SDK init or NWC relay handshake.
                async let wallet: Void = walletStore.startIfConfigured()
                _ = await (feed, messages, notifications, groups, emoji, hashtagSets, peopleLists, noteLists, relaySettings, wallet)
            }
        }
        // A list from another device, or a move to another inbox, arrives after the start.
        .onChange(of: RelaySettingsRepository.shared.dmRelays) {
            Task { await messagesVM.followInboxList() }
        }
        .onDisappear {
            viewModel.stop()
            messagesVM.stop()
            notificationsVM.stop()
            groupListVM.stop()
            searchVM.stop()
            MissingProfileWatcher.shared.stop()
        }
        .sheet(isPresented: $showInterfaceSettings) {
            NavigationStack {
                InterfaceSettingsView()
            }
        }
        .sheet(isPresented: $showKeys) {
            NavigationStack {
                KeysSettingsView(keypair: keypair)
            }
        }
        .sheet(isPresented: $showRelaySettings) {
            NavigationStack {
                RelaySettingsView(keypair: keypair)
            }
        }
        .sheet(item: $pendingAuthRequest) { req in
            RelayAuthApprovalSheet(
                relayUrl: req.relayUrl,
                keypair: keypair,
                onDismiss: { pendingAuthRequest = nil }
            )
        }
        .sheet(isPresented: $showCustomEmojis) {
            NavigationStack {
                CustomEmojiSettingsView(keypair: keypair)
            }
        }
        .sheet(isPresented: $showLists) {
            NavigationStack {
                ListsHubView(
                    keypair: keypair,
                    onViewPeopleFeed: { list in
                        showLists = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(350))
                            feedPath.append(PeopleListFeedRoute(dTag: list.dTag))
                            selectedTab = .feed
                        }
                    },
                    onViewNoteFeed: { list in
                        showLists = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(350))
                            feedPath.append(NoteListFeedRoute(dTag: list.dTag))
                            selectedTab = .feed
                        }
                    }
                )
                .navigationDestination(for: PeopleListEditorRoute.self) { route in
                    PeopleListEditorView(
                        keypair: keypair,
                        dTag: route.dTag,
                        onViewFeed: { list in
                            showLists = false
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(350))
                                feedPath.append(PeopleListFeedRoute(dTag: list.dTag))
                                selectedTab = .feed
                            }
                        }
                    )
                }
                .navigationDestination(for: NoteListEditorRoute.self) { route in
                    NoteListEditorView(
                        keypair: keypair,
                        dTag: route.dTag,
                        onViewFeed: { list in
                            showLists = false
                            Task { @MainActor in
                                try? await Task.sleep(for: .milliseconds(350))
                                feedPath.append(NoteListFeedRoute(dTag: list.dTag))
                                selectedTab = .feed
                            }
                        }
                    )
                }
            }
        }
        .sheet(isPresented: $showHashtagSets) {
            NavigationStack {
                HashtagSetsView(
                    keypair: keypair,
                    onViewFeed: { set in
                        showHashtagSets = false
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(350))
                            feedPath.append(HashtagFeedRoute(setDTag: set.dTag))
                            selectedTab = .feed
                        }
                    }
                )
            }
        }
        .sheet(isPresented: $showCompose) {
            ComposeView(keypair: keypair, mode: .new)
        }
        // Reply / quote / emoji-reaction composers and the zap sheet from any
        // feed card present here, from the stable root — never from the
        // recyclable card row. See `ComposePresenter`.
        .sheet(item: $presenter.request) { req in
            switch req {
            case .reply(let parent, let root):
                ComposeView(keypair: keypair, mode: .reply(parent: parent, root: root))
            case .quote(let event):
                ComposeView(keypair: keypair, mode: .quote(event))
            case .newNote(let text, let suggestions):
                ComposeView(keypair: keypair, initialText: text, suggestedHashtags: suggestions)
            case .emoji(_, let onPick):
                EmojiLibrarySheet(mode: .pickForReaction { picked in
                    onPick(picked)
                    composePresenter.request = nil
                })
            case .zap(let zap):
                // Hosted here for the same reason as the composers: the zap
                // sheet raises the keyboard, and presenting it from the
                // recyclable card row produced the open/close loop (a
                // diagnostic trace on 2026-06-07 showed keyboard willShow →
                // presenting row recycled ~2ms later → sheet torn down → the
                // card's surviving @State re-presents, looping).
                ZapSheet(
                    store: walletStore,
                    recipientPubkey: zap.recipientPubkey,
                    recipientLud16: zap.recipientLud16,
                    recipientName: zap.recipientName,
                    eventId: zap.eventId,
                    relayHints: zap.relayHints,
                    extraTags: zap.extraTags,
                    forcePrivate: zap.forcePrivate,
                    onSuccess: zap.onSuccess,
                    dismiss: { composePresenter.request = nil }
                )
            case .noteReview(let review):
                // Hosted here for the same reason: the draft editor raises the
                // keyboard. See `ComposePresenter.openNoteReview`.
                NoteReviewSheet(
                    parent: review.parent,
                    imageUrls: review.imageUrls,
                    keypair: keypair,
                    onViewReply: { reply in
                        composePresenter.request = nil
                        review.onViewReply?(reply)
                    }
                )
            }
        }
        .sheet(item: $reopenDraft) { draft in
            ComposeView(keypair: keypair, draft: draft)
        }
        .sheet(item: $reportPresenter.target) { target in
            ReportSheet(target: target, keypair: keypair)
        }
        .biteDeleteSheet()
        .sheet(item: $pendingShare) { share in
            if let text = share.text {
                ComposeView(keypair: keypair, initialText: text)
            } else {
                ComposeView(keypair: keypair, pendingAttachmentProviders: share.providers)
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .pendingShareReceived)) { note in
            guard let item = note.object as? PendingShareItem else { return }
            pendingShare = item
        }
        .onChange(of: settings.autoHideFeedBars) { _, enabled in
            // Switched off while the bars are down: bring them back now
            // rather than leaving them stranded until the next scroll up.
            if !enabled { showFeedBarsOnReentry() }
        }
        .onChange(of: settings.showsLiveContent) { _, enabled in
            // Apply the "Show live streams" switch immediately: start or tear
            // down NIP-53 discovery without waiting for the next app launch.
            viewModel.liveContentSettingChanged(enabled)
        }
        .onChange(of: draftToast.pendingDraft?.dTag) { _, dTag in
            // ComposeView's autosave-on-dismiss writes the draft here from
            // whichever surface presented it; translate that into the shared
            // success pill, with a tap action that reopens the draft. Consume
            // the store entry so the same draft doesn't re-fire on next change.
            guard dTag != nil, let draft = draftToast.pendingDraft else { return }
            draftToast.pendingDraft = nil
            SuccessToast.shared.show(
                "Draft saved",
                icon: "tray.and.arrow.down.fill",
                duration: 3.5
            ) {
                reopenDraft = draft
            }
        }
        .sheet(isPresented: $showRelayPicker) {
            RelayPickerSheet(
                keypair: keypair,
                onSelectRelay: { url in viewModel.selectRelay(url: url) },
                onSelectRelaySet: { set in viewModel.selectRelaySet(set) }
            )
        }
        .sheet(isPresented: $showSocialGraph) {
            SocialGraphView(keypair: keypair)
        }
        .sheet(isPresented: $showSafety) {
            NavigationStack {
                SafetySettingsView(keypair: keypair)
            }
        }
        .sheet(isPresented: $showProofOfWork) {
            NavigationStack {
                ProofOfWorkSettingsView()
            }
        }
        .sheet(isPresented: $showAbout) {
            NavigationStack {
                AboutView()
            }
        }
        .sheet(isPresented: $showAccount) {
            NavigationStack {
                AccountSettingsView(account: AccountSettingsView.Account(
                    keypair: keypair,
                    walletStore: walletStore,
                    onDeleted: { next in
                        showAccount = false
                        if let next {
                            onSwitchAccount(next)
                        } else {
                            onLogout()
                        }
                    }
                ))
            }
        }
        .sheet(isPresented: $showMediaServers) {
            NavigationStack {
                MediaServersView(keypair: keypair)
            }
        }
        .sheet(isPresented: $showDataRecovery) {
            LazarusRecoveryScreen(keypair: keypair)
        }
        .sheet(isPresented: $showDraftsScheduled) {
            DraftsScheduledView(keypair: keypair)
        }
        .sheet(isPresented: $showCookingUtilitiesSheet) {
            CookingUtilitiesSheet(
                store: cookingTimers,
                onDismiss: { showCookingUtilitiesSheet = false }
            )
        }
        .sheet(isPresented: $showPolls) {
            PollsView(keypair: keypair, onOpenPoll: { eventId, authorPubkey in
                showPolls = false
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    feedPath.append(ThreadRoute(eventId: eventId, authorPubkey: authorPubkey))
                    selectedTab = .feed
                }
            })
        }
        .sheet(isPresented: $showMemories) {
            // Same hand-off as PollsView: dismiss, then push the typed route
            // on the feed stack once the sheet is gone.
            MemoriesView(pubkey: keypair.pubkey, onRoute: { route in
                showMemories = false
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(350))
                    switch route {
                    case .thread(let eventId, let authorPubkey):
                        feedPath.append(ThreadRoute(eventId: eventId, authorPubkey: authorPubkey))
                    case .profile(let pubkey):
                        feedPath.append(ProfileRoute(pubkey: pubkey))
                    case .hashtag(let tag):
                        feedPath.append(HashtagFeedRoute(tag: tag))
                    }
                    selectedTab = .feed
                }
            })
        }
        .onChange(of: pipCoordinator.restoreRequest) { _, request in
            guard let request else { return }
            switch request {
            case .liveStream(let route):
                selectedTab = .feed
                feedPath.append(route)
            case .fullscreenVideo(let url, let atSeconds):
                pipRestoreVideo = PiPVideoRestoreItem(url: url, startSeconds: atSeconds)
            }
            pipCoordinator.clearRestoreRequest()
        }
        .fullScreenCover(item: $pipRestoreVideo) { item in
            FullScreenVideoView(url: item.url, startSeconds: item.startSeconds)
        }
    }

    /// The sidebar drawer, in its own property: its initializer takes two
    /// dozen closures, and inline in the root `ZStack` it pushed the `body`
    /// expression past what the type checker will take once the Feed Relay
    /// row added more.
    private var drawer: some View {
        SidebarDrawerView(
            profile: viewModel.userProfile,
            keypair: keypair,
            onClose: { closeDrawer() },
            isVisible: drawerOpen,
            onSelectTab: { tab in
                selectedTab = tab
                closeDrawer()
            },
            onLogout: {
                closeDrawer()
                Task {
                    let currentPubkey = keypair.pubkey
                    // Remote signer: tell it the session is over and drop the
                    // app key (NIP-46 "Ending a session").
                    if keypair.isRemote {
                        await Nip46Manager.shared.endSession(pubkey: currentPubkey)
                    }
                    if let next = await AccountLogout.run(pubkey: currentPubkey, deviceWipe: AppDataDeviceWipe()) {
                        onSwitchAccount(next)
                    } else {
                        onLogout()
                    }
                }
            },
            onSwitchAccount: { newKeypair in
                closeDrawer()
                onSwitchAccount(newKeypair)
            },
            onAddAccount: {
                closeDrawer()
                onAddAccount()
            },
            onOpenProfile: {
                closeDrawer()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(280))
                    selectedTab = .feed
                    feedPath.append(ProfileRoute(pubkey: keypair.pubkey))
                }
            },
            onOpenProfileByPubkey: { scannedPubkey in
                closeDrawer()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(280))
                    selectedTab = .feed
                    feedPath.append(ProfileRoute(pubkey: scannedPubkey))
                }
            },
            onOpenInterface: {
                closeDrawer()
                showInterfaceSettings = true
            },
            onOpenKeys: {
                closeDrawer()
                showKeys = true
            },
            onOpenDraftsScheduled: {
                closeDrawer()
                showDraftsScheduled = true
            },
            onOpenGadgets: {
                closeDrawer()
                showCookingUtilitiesSheet = true
            },
            onOpenCustomEmojis: {
                closeDrawer()
                showCustomEmojis = true
            },
            onOpenLists: {
                closeDrawer()
                showLists = true
            },
            onOpenPolls: {
                closeDrawer()
                showPolls = true
            },
            onOpenBites: {
                closeDrawer()
                Task { @MainActor in
                    try? await Task.sleep(for: .milliseconds(280))
                    selectedTab = .feed
                    feedPath.append(BitesRoute())
                }
            },
            onOpenMemories: {
                closeDrawer()
                showMemories = true
            },
            onOpenHashtagSets: {
                closeDrawer()
                showHashtagSets = true
            },
            onOpenSocialGraph: {
                closeDrawer()
                showSocialGraph = true
            },
            onOpenSafety: {
                closeDrawer()
                showSafety = true
            },
            onOpenProofOfWork: {
                closeDrawer()
                showProofOfWork = true
            },
            onOpenRelays: {
                closeDrawer()
                showRelaySettings = true
            },
            onOpenMediaServers: {
                closeDrawer()
                showMediaServers = true
            },
            connectedRelayCount: DrawerRelayRow.count(
                kind: viewModel.currentKind,
                generalConnected: viewModel.connectedRelayCount
            ),
            onOpenRelayPicker: {
                closeDrawer()
                showRelayPicker = true
            },
            onOpenAbout: {
                closeDrawer()
                showAbout = true
            },
            onOpenDataRecovery: {
                closeDrawer()
                showDataRecovery = true
            },
            onOpenAccount: {
                closeDrawer()
                showAccount = true
            }
        )
        .frame(width: drawerWidth)
        .frame(maxHeight: .infinity)
        .background(Color.wispBackground)
        .offset(x: drawerOpen ? drawerDragOffset : -drawerWidth)
        .animation(.smooth(duration: 0.25), value: drawerOpen)
        .gesture(drawerDragGesture)
    }

    /// `mainShell` plus the Cheffy cover. The cover used to sit on the
    /// recipes tab's stack; it is hosted above both tabs so My Kitchen's
    /// Intelligence menu and the feed top bar's button present the one
    /// cover. A published recipe lands on the Recipes tab whichever tab
    /// opened Cheffy. Its own property so the root `body` expression stays
    /// within what the type checker will take.
    private var shellWithCheffyCover: some View {
        mainShell
            .fullScreenCover(isPresented: $showCheffy) {
                CheffyView(
                    keypair: keypair,
                    onPublished: { author, dTag in
                        showCheffy = false
                        selectedTab = .recipes
                        recipesPath.append(RecipeRoute(author: author, dTag: dTag))
                    },
                    onDismiss: { showCheffy = false }
                )
            }
    }


    /// The feed tab's navigation stack — the one feed surface (OnlyFood or
    /// the general feed by `viewModel.currentKind`). Rendered ALWAYS (see
    /// `mainShell`), merely hidden when another tab is active, so its feed
    /// `ScrollView` is never torn down on a tab switch. SwiftUI preserves the scroll position of
    /// views it doesn't destroy, so the user returns to exactly where they were
    /// — with zero scroll tracking and nothing added to the scroll hot path.
    /// `feedContent` applies the same rule to its two bodies (§7).
    private var feedTab: some View {
        NavigationStack(path: $feedPath) {
            ZStack(alignment: .bottomTrailing) {
                feedContent
                // Compose FAB (§8): on OnlyFood, the composer with the
                // tappable food-tag pills through the app-level
                // `ComposePresenter` (no seed text); every other kind opens
                // the plain composer. Same drawer / watch-only gating as before.
                if !drawerOpen && !isWatchOnly {
                    ComposeFAB {
                        let suggestions = FeedTabRouting.composeSuggestions(for: viewModel.currentKind)
                        if !suggestions.isEmpty {
                            composePresenter.openNewNote(suggestedHashtags: suggestions)
                        } else {
                            showCompose = true
                        }
                    }
                        .accessibilityIdentifier(viewModel.currentKind == .onlyFood ? "new-food-post" : "new-post")
                        .padding(.trailing, 18)
                        .padding(.bottom, 32 + (audioPlayer.currentTrack != nil ? MiniAudioPlayerView.collapsedHeight : 0))
                        .opacity(feedFabOpacity)
                        .animation(.easeInOut(duration: 0.2), value: feedFabOpacity)
                        .animation(.smooth(duration: 0.22), value: audioPlayer.currentTrack != nil)
                }
                // Minimized tab bar (`FeedBarsRestoreChip`): opposite the
                // FAB with centers level. Shown only once the collapse has
                // settled (`restoreChipShown`) — this ZStack's bottom edge
                // travels down with the tab bar for the length of the
                // animation, and anything pinned to it meanwhile slides.
                // `showsFeedBarsRestore` in the condition too: a tap (or any
                // restore) removes the circle in the same update that raises
                // the bars, not one `onChange` later.
                if restoreChipShown && showsFeedBarsRestore {
                    feedBarsRestoreChip
                        .padding(.leading, 18)
                        .padding(.bottom, 32 + (56 - FeedBarsRestoreChip.size) / 2
                                 + (audioPlayer.currentTrack != nil ? MiniAudioPlayerView.collapsedHeight : 0))
                        // Same scroll-phase fade as the FAB beside it.
                        .opacity(feedFabOpacity)
                        .animation(.easeInOut(duration: 0.2), value: feedFabOpacity)
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                        // Fades in where it sits; leaves at once, so it
                        // never rides the edge back up on restore.
                        .transition(.asymmetric(insertion: .opacity, removal: .identity))
                }
            }
            .onChange(of: showsFeedBarsRestore) { _, show in
                restoreChipGeneration &+= 1
                if show {
                    let generation = restoreChipGeneration
                    Task { @MainActor in
                        try? await Task.sleep(for: .milliseconds(220))
                        guard generation == restoreChipGeneration, showsFeedBarsRestore else { return }
                        withAnimation(.easeOut(duration: 0.15)) { restoreChipShown = true }
                    }
                } else {
                    var instant = Transaction()
                    instant.disablesAnimations = true
                    withTransaction(instant) { restoreChipShown = false }
                }
            }
            // Frosted unified top header — same `.regularMaterial` look as
            // ProfileView. Inside the NavigationStack so it auto-disappears
            // when the user pushes a destination, and content scrolls under
            // it instead of starting below an opaque bar.
            // One flat alpha layer over the status-bar strip and the bar
            // together (Android wraps the whole top app bar in a 0.85-alpha
            // Box); a gradient reads as a seam between the two.
            //
            // Chrome auto-hide: only the control row collapses (bottom-
            // anchored, so it shrinks up into the status-bar strip). The
            // strip itself, the 10pt breather below it and the hairline
            // stay painted whatever the bars are doing, so feed content
            // scrolls under the clock without touching it and the "where
            // chrome starts" line never disappears — Android's column of
            // status-bar spacer, 10dp spacer, AnimatedVisibility, divider.
            .safeAreaInset(edge: .top, spacing: 0) {
                VStack(spacing: 0) {
                    Color.clear.frame(height: FeedBarsLayout.topBreather)
                    CollapsingBar(visible: viewModel.barsVisible, anchor: .bottom) {
                        topBar
                    }
                    FeedBarsLayout.hairline
                }
                .background(
                    Color.wispBackground.opacity(0.85)
                        .ignoresSafeArea(edges: .top)
                )
                // Test hook: the chrome's collapsed state as a value, since
                // a clipped, accessibility-hidden row stays in the tree and
                // its hittability is not a reliable signal.
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("feed-top-chrome")
                .accessibilityValue(viewModel.barsVisible ? "up" : "down")
            }
            // The NavigationStack paints the system background (black in
            // dark mode) over the root ZStack's `wispBackground`, so the
            // feed must paint its own like every other tab does — without
            // this the feed reads black instead of the theme's dark navy.
            .background(Color.wispBackground)
            .navigationDestination(for: ProfileRoute.self) { route in
                ProfileView(
                    pubkey: route.pubkey,
                    activeUserPubkey: keypair.pubkey,
                    onProfileTap: { pk in feedPath.append(ProfileRoute(pubkey: pk)) },
                    onNoteTap: { eid in feedPath.append(ThreadRoute(eventId: eid, authorPubkey: route.pubkey)) },
                    onHashtagTap: { tag in feedPath.append(HashtagFeedRoute(tag: tag)) },
                    path: $feedPath
                )
            }
            .navigationDestination(for: ThreadRoute.self) { route in
                ThreadView(
                    seedEventId: route.eventId,
                    authorHint: route.authorPubkey,
                    keypair: keypair,
                    path: $feedPath,
                    chain: $feedThreadChain,
                    scrollToId: route.scrollToId
                )
            }
            .navigationDestination(for: LiveStreamRoute.self) { route in
                LiveStreamView(route: route, keypair: keypair)
                    .environment(walletStore)
            }
            .navigationDestination(for: ArticleRoute.self) { route in
                ArticleView(route: route, keypair: keypair, path: $feedPath)
            }
            .navigationDestination(for: VideoRoute.self) { route in
                VideoView(route: route, keypair: keypair, path: $feedPath)
            }
            .recipeNavigation(keypair: keypair, path: $feedPath)
            .navigationDestination(for: HashtagFeedRoute.self) { route in
                hashtagFeedView(for: route, path: $feedPath)
            }
            .bitesNavigation(keypair: keypair, inFront: selectedTab == .feed && !drawerOpen, path: $feedPath)
            .navigationDestination(for: PeopleListFeedRoute.self) { route in
                PeopleListFeedView(
                    keypair: keypair,
                    dTag: route.dTag,
                    onProfileTap: { pubkey in
                        feedPath.append(ProfileRoute(pubkey: pubkey))
                    },
                    onNoteTap: { eventId in
                        feedPath.append(ThreadRoute(eventId: eventId, authorPubkey: ""))
                    },
                    onHashtagTap: { tag in
                        feedPath.append(HashtagFeedRoute(tag: tag))
                    },
                    onCardTap: { event in
                        ArticleTapRouting.appendCardTap(to: &feedPath, event: event)
                    }
                )
            }
            .navigationDestination(for: NoteListFeedRoute.self) { route in
                NoteListFeedView(
                    keypair: keypair,
                    dTag: route.dTag,
                    onProfileTap: { pubkey in
                        feedPath.append(ProfileRoute(pubkey: pubkey))
                    },
                    onNoteTap: { eventId in
                        feedPath.append(ThreadRoute(eventId: eventId, authorPubkey: ""))
                    },
                    onHashtagTap: { tag in
                        feedPath.append(HashtagFeedRoute(tag: tag))
                    },
                    onCardTap: { event in
                        ArticleTapRouting.appendCardTap(to: &feedPath, event: event)
                    }
                )
            }
            // OnlyFood's one-shot start lives on the feed tab's appear path
            // (it used to be OnlyFoodFeedView's `.task`), gated on the kind.
            // `start()` is latched, so tab re-appears and kind switches never
            // re-issue the REQ (§7.4); no prewarming for other kinds.
            .onAppear {
                FeedTabRouting.ensureOnlyFoodStarted(kind: viewModel.currentKind, onlyFood: onlyfoodFeedVM)
                FeedTabRouting.syncFresh(kind: viewModel.currentKind, fresh: freshFeedVM)
            }
            .onChange(of: viewModel.currentKind) { _, kind in
                FeedTabRouting.ensureOnlyFoodStarted(kind: kind, onlyFood: onlyfoodFeedVM)
                // Fresh's socket is open only while Fresh is selected.
                FeedTabRouting.syncFresh(kind: kind, fresh: freshFeedVM)
                // The bodies swap and each keeps its own scroll position:
                // drop both baselines so the incoming body's first offset
                // event records where it is rather than diffing against the
                // offset it had when it was last visible. The bars keep
                // their state, as on Android where a kind change is the
                // same screen.
                onlyFoodBarsScroll.reset()
                generalBarsScroll.reset()
                freshBarsScroll.reset()
            }
            .onChange(of: feedPath.count) { was, count in
                // Back on the feed root from a thread / profile / list the
                // bars start visible, as on Android where returning to the
                // FEED route re-composes FeedScreen. While something is
                // pushed, `bottomBarVisible` keeps the tab bar up on its own.
                if was > 0, count == 0 { showFeedBarsOnReentry() }
            }
            // §7 picker re-pin, guarded like Android's `prevMode`: the initial
            // observation only records the landing kind; a general kind
            // picked later lands at the top of its rebuilt list with
            // following re-armed; OnlyFood picked later keeps the position
            // the user left (the PR 2 regression). Tab re-entry never gets
            // here — the feed tab stays mounted.
            .onChange(of: viewModel.currentKind, initial: true) { _, kind in
                if FeedTabRouting.repinTarget(afterObserving: kind, tracker: &kindSwitchTracker) == .general {
                    generalFollow.follow()
                    generalRepinTrigger &+= 1
                }
            }
            .navigationDestination(for: TrendingFeedRoute.self) { _ in
                TrendingFeedView(
                    keypair: keypair,
                    onProfileTap: { pubkey in
                        feedPath.append(ProfileRoute(pubkey: pubkey))
                    },
                    onNoteTap: { eventId in
                        feedPath.append(ThreadRoute(eventId: eventId, authorPubkey: ""))
                    },
                    onHashtagTap: { tag in
                        feedPath.append(HashtagFeedRoute(tag: tag))
                    },
                    onCardTap: { event in
                        ArticleTapRouting.appendCardTap(to: &feedPath, event: event)
                    }
                )
            }
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var recipesTab: some View {
        NavigationStack(path: $recipesPath) {
            ZStack(alignment: .bottomTrailing) {
                RecipeFeedView(
                    keypair: keypair,
                    path: $recipesPath,
                    onOpenDrawer: openDrawer,
                    avatarURL: viewModel.userProfile?.picture,
                    onSousChef: SousChefGate.entryVisible() ? { showSousChef = true } : nil,
                    onCheffy: CheffyGate.entryVisible() ? { showCheffy = true } : nil,
                    onGadgets: { showCookingUtilitiesSheet = true },
                    gadgetsActive: showCookingUtilitiesSheet,
                    viewModel: recipeFeedVM
                )
                if !drawerOpen && !isWatchOnly {
                    RecipeComposeFAB { showRecipeCompose = true }
                        .padding(.trailing, 18)
                        .padding(.bottom, 32 + (audioPlayer.currentTrack != nil ? MiniAudioPlayerView.collapsedHeight : 0))
                        .animation(.smooth(duration: 0.22), value: audioPlayer.currentTrack != nil)
                }
            }
            .navigationDestination(for: ProfileRoute.self) { route in
                ProfileView(
                    pubkey: route.pubkey,
                    activeUserPubkey: keypair.pubkey,
                    onProfileTap: { pk in recipesPath.append(ProfileRoute(pubkey: pk)) },
                    onNoteTap: { eid in recipesPath.append(ThreadRoute(eventId: eid, authorPubkey: route.pubkey)) },
                    onHashtagTap: { tag in recipesPath.append(HashtagFeedRoute(tag: tag)) },
                    path: $recipesPath
                )
            }
            .navigationDestination(for: HashtagFeedRoute.self) { route in
                hashtagFeedView(for: route, path: $recipesPath)
            }
            .navigationDestination(for: ThreadRoute.self) { route in
                ThreadView(
                    seedEventId: route.eventId,
                    authorHint: route.authorPubkey,
                    keypair: keypair,
                    path: $recipesPath,
                    chain: $recipesThreadChain,
                    scrollToId: route.scrollToId
                )
            }
            .navigationDestination(for: ArticleRoute.self) { route in
                ArticleView(route: route, keypair: keypair, path: $recipesPath)
            }
            .navigationDestination(for: VideoRoute.self) { route in
                VideoView(route: route, keypair: keypair, path: $recipesPath)
            }
            .recipeNavigation(keypair: keypair, path: $recipesPath)
            .bitesNavigation(keypair: keypair, inFront: selectedTab == .recipes && !drawerOpen, path: $recipesPath)
            .toolbar(.hidden, for: .navigationBar)
            .fullScreenCover(isPresented: $showRecipeCompose) {
                RecipeComposeView(
                    keypair: keypair,
                    session: .create,
                    onPublished: { author, dTag in
                        showRecipeCompose = false
                        recipesPath.append(RecipeRoute(author: author, dTag: dTag))
                    },
                    onDismiss: { showRecipeCompose = false }
                )
            }
            .fullScreenCover(isPresented: $showSousChef) {
                SousChefView(
                    keypair: keypair,
                    onPublished: { author, dTag, savedToCookbook in
                        showSousChef = false
                        if savedToCookbook {
                            SuccessToast.shared.show(SousChefGate.savedToast)
                        }
                        recipesPath.append(RecipeRoute(author: author, dTag: dTag))
                    },
                    onDismiss: { showSousChef = false }
                )
            }
        }
    }

    /// My Kitchen (Concern 3.2). Switch-mounted like Search/Notifications —
    /// the Saved and Published repositories are singletons with their own
    /// one-shot load guards, so a tab re-entry cannot re-issue an identical
    /// filter (§7.4).
    private var kitchenTab: some View {
        NavigationStack(path: $kitchenPath) {
            MyKitchenView(
                keypair: keypair,
                path: $kitchenPath,
                onOpenDrawer: openDrawer,
                avatarURL: viewModel.userProfile?.picture,
                onBrowseRecipes: { selectedTab = .recipes },
                onCreateRecipe: {
                    // The form is presented by the Recipes tab.
                    selectedTab = .recipes
                    showRecipeCompose = true
                }
            )
            .navigationDestination(for: ProfileRoute.self) { route in
                ProfileView(
                    pubkey: route.pubkey,
                    activeUserPubkey: keypair.pubkey,
                    onProfileTap: { pk in kitchenPath.append(ProfileRoute(pubkey: pk)) },
                    onNoteTap: { eid in kitchenPath.append(ThreadRoute(eventId: eid, authorPubkey: route.pubkey)) },
                    onHashtagTap: { tag in kitchenPath.append(HashtagFeedRoute(tag: tag)) },
                    path: $kitchenPath
                )
            }
            .navigationDestination(for: HashtagFeedRoute.self) { route in
                hashtagFeedView(for: route, path: $kitchenPath)
            }
            .navigationDestination(for: ThreadRoute.self) { route in
                ThreadView(
                    seedEventId: route.eventId,
                    authorHint: route.authorPubkey,
                    keypair: keypair,
                    path: $kitchenPath,
                    chain: $kitchenThreadChain,
                    scrollToId: route.scrollToId
                )
            }
            .navigationDestination(for: ArticleRoute.self) { route in
                ArticleView(route: route, keypair: keypair, path: $kitchenPath)
            }
            .navigationDestination(for: VideoRoute.self) { route in
                VideoView(route: route, keypair: keypair, path: $kitchenPath)
            }
            .recipeNavigation(keypair: keypair, path: $kitchenPath)
            .bitesNavigation(keypair: keypair, inFront: selectedTab == .kitchen && !drawerOpen, path: $kitchenPath)
            .toolbar(.hidden, for: .navigationBar)
        }
    }

    private var mainShell: some View {
        VStack(spacing: 0) {
            ZStack {
                // The feed is kept mounted (hidden) rather than switched away,
                // so its ScrollViews survive tab changes and SwiftUI restores
                // the scroll position for free, and so the OnlyFood VM's
                // one-shot cache survives too (§7.4). See `feedTab`.
                feedTab
                    .opacity(selectedTab == .feed ? 1 : 0)
                    .allowsHitTesting(selectedTab == .feed)
                    .accessibilityHidden(selectedTab != .feed)

                // Recipes stays mounted so the cache-seeded grid and its
                // ScrollView survive tab changes — the same reason home
                // stays mounted, and so `.task` cannot re-issue the feed
                // REQ (§7.4).
                recipesTab
                    .opacity(selectedTab == .recipes ? 1 : 0)
                    .allowsHitTesting(selectedTab == .recipes)
                    .accessibilityHidden(selectedTab != .recipes)

                switch selectedTab {
                case .feed, .recipes:
                    EmptyView()
                case .messages:
                    MessagesView(viewModel: messagesVM, groupListVM: groupListVM, path: $messagesPath)
                case .search:
                    NavigationStack(path: $searchPath) {
                        SearchView(keypair: keypair, viewModel: searchVM, path: $searchPath)
                            .navigationDestination(for: ProfileRoute.self) { route in
                                ProfileView(
                                    pubkey: route.pubkey,
                                    activeUserPubkey: keypair.pubkey,
                                    onProfileTap: { pk in searchPath.append(ProfileRoute(pubkey: pk)) },
                                    onNoteTap: { eid in searchPath.append(ThreadRoute(eventId: eid, authorPubkey: route.pubkey)) },
                                    onHashtagTap: { tag in searchPath.append(HashtagFeedRoute(tag: tag)) },
                                    path: $searchPath
                                )
                            }
                            .navigationDestination(for: HashtagFeedRoute.self) { route in
                                hashtagFeedView(for: route, path: $searchPath)
                            }
                            .navigationDestination(for: ThreadRoute.self) { route in
                                ThreadView(
                                    seedEventId: route.eventId,
                                    authorHint: route.authorPubkey,
                                    keypair: keypair,
                                    path: $searchPath,
                                    chain: $searchThreadChain,
                                    scrollToId: route.scrollToId
                                )
                            }
                            .navigationDestination(for: ArticleRoute.self) { route in
                                ArticleView(route: route, keypair: keypair, path: $searchPath)
                            }
                            .navigationDestination(for: VideoRoute.self) { route in
                                VideoView(route: route, keypair: keypair, path: $searchPath)
                            }
                            .recipeNavigation(keypair: keypair, path: $searchPath)
                            .bitesNavigation(keypair: keypair, inFront: selectedTab == .search && !drawerOpen, path: $searchPath)
                            .toolbar(.hidden, for: .navigationBar)
                    }
                case .notifications:
                    NavigationStack(path: $notificationsPath) {
                        NotificationsView(
                            viewModel: notificationsVM,
                            onPeerTap: { pubkey in
                                notificationsPath.append(ProfileRoute(pubkey: pubkey))
                            },
                            onDmTap: { _ in
                                selectedTab = .messages
                            },
                            onNoteTap: { eventId, authorHint in
                                // Kind-30023 (recipe vs article) is classified
                                // from the cached notification event. Cache miss
                                // or a regular note still opens the thread —
                                // never a recipe screen with no event.
                                if let event = NotificationRepository.shared.event(forId: eventId),
                                   event.kind == RecipeParser.recipeKind {
                                    ArticleTapRouting.appendLongForm(
                                        to: &notificationsPath,
                                        event: event,
                                        author: event.pubkey,
                                        dTag: RecipeParser.dTag(event)
                                    )
                                } else if let event = NotificationRepository.shared.event(forId: eventId),
                                          let route = VideoRoute(event: event) {
                                    notificationsPath.append(route)
                                } else {
                                    // Prefer the actual reply author (passed up from
                                    // the row) over keypair.pubkey — gives ThreadView
                                    // a relay set that actually has the focal +
                                    // ancestors instead of the user's own inbox.
                                    notificationsPath.append(ThreadRoute(
                                        eventId: eventId,
                                        authorPubkey: authorHint ?? keypair.pubkey
                                    ))
                                }
                            },
                            onHashtagTap: { tag in
                                notificationsPath.append(HashtagFeedRoute(tag: tag))
                            }
                        )
                        .navigationDestination(for: ProfileRoute.self) { route in
                            ProfileView(
                                pubkey: route.pubkey,
                                activeUserPubkey: keypair.pubkey,
                                onProfileTap: { pk in notificationsPath.append(ProfileRoute(pubkey: pk)) },
                                onNoteTap: { eid in notificationsPath.append(ThreadRoute(eventId: eid, authorPubkey: route.pubkey)) },
                                onHashtagTap: { tag in notificationsPath.append(HashtagFeedRoute(tag: tag)) },
                                path: $notificationsPath
                            )
                        }
                        .navigationDestination(for: HashtagFeedRoute.self) { route in
                            hashtagFeedView(for: route, path: $notificationsPath)
                        }
                        .navigationDestination(for: ThreadRoute.self) { route in
                            ThreadView(
                                seedEventId: route.eventId,
                                authorHint: route.authorPubkey,
                                keypair: keypair,
                                path: $notificationsPath,
                                chain: $notificationsThreadChain,
                                scrollToId: route.scrollToId
                            )
                        }
                        .navigationDestination(for: ArticleRoute.self) { route in
                            ArticleView(route: route, keypair: keypair, path: $notificationsPath)
                        }
                            .navigationDestination(for: VideoRoute.self) { route in
                                VideoView(route: route, keypair: keypair, path: $notificationsPath)
                        }
                        .recipeNavigation(keypair: keypair, path: $notificationsPath)
                        .bitesNavigation(keypair: keypair, inFront: selectedTab == .notifications && !drawerOpen, path: $notificationsPath)
                        .toolbar(.hidden, for: .navigationBar)
                    }
                case .kitchen:
                    kitchenTab
                // 3.2 retired the `.kitchen` placeholder — every tab now
                // has real content, so the switch is exhaustive without a
                // placeholder fall-through.
                case .wallet:
                    NavigationStack {
                        WalletView(store: walletStore)
                            .toolbar(.hidden, for: .navigationBar)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            // Animation modifier scoped to the audio-player slot only. Hoisting
            // it onto the surrounding VStack made the player toggle catch any
            // unrelated state change in the active tab (notifications,
            // timeline) in the same frame, producing a "float-down" of late
            // arriving rows over existing content.
            FloatingTimerBar(
                store: cookingTimers,
                isSheetVisible: showCookingUtilitiesSheet,
                onExpand: { showCookingUtilitiesSheet = true }
            )

            // The separator above the tab row moved into `bottomBar` as the
            // chrome hairline, which stays whether the row is up or down and
            // now also sits under the mini player, as Android's does.
            Group {
                if audioPlayer.currentTrack != nil {
                    MiniAudioPlayerView()
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .animation(.smooth(duration: 0.22), value: audioPlayer.currentTrack != nil)

            bottomBar
        }
        .background(Color.wispBackground)
    }

    // MARK: - Drawer

    private func openDrawer() {
        drawerDragOffset = 0
        withAnimation(.smooth(duration: 0.25)) { drawerOpen = true }
    }

    private func closeDrawer() {
        withAnimation(.smooth(duration: 0.25)) {
            drawerOpen = false
            drawerDragOffset = 0
        }
    }

    private var drawerDragGesture: some Gesture {
        DragGesture(minimumDistance: 10)
            .onChanged { value in
                guard drawerOpen else { return }
                drawerDragOffset = min(0, value.translation.width)
            }
            .onEnded { value in
                guard drawerOpen else { return }
                if value.translation.width < -drawerWidth * 0.3 {
                    closeDrawer()
                } else {
                    withAnimation(.smooth(duration: 0.2)) { drawerDragOffset = 0 }
                }
            }
    }

    // MARK: - Top Bar

    /// Avatar · (content filter) · centred picker · Cheffy. The online-users
    /// pill and the relay-count menu left the bar (feed/onlyfood-polish):
    /// relay selection is the drawer's Feed Relay row and the picker's Relay
    /// entry; Online Now was removed outright. Membership is
    /// `FeedTopBarLayout.controls`, pinned by `FeedTopBarPolishTests`.
    private var topBar: some View {
        let controls = FeedTopBarLayout.controls(
            kind: viewModel.currentKind,
            cheffyVisible: CheffyGate.entryVisible()
        )
        return FeedTopBarFrame {
            profileAvatar
            // The content filter does not apply to the hashtag-backed
            // OnlyFood feed.
            if controls.contains(.contentFilter) {
                contentFilterButton
            }
        } center: {
            feedPicker
        } trailing: {
            // Tight group, not two widely-spaced buttons. `FeedTopBarFrame`
            // spaces its children 12 pt apart, which on top of the padding
            // inside each 44 pt target left the cup adrift in the middle of
            // the bar and crowding the picker. Android does the same thing
            // for the same reason — see the
            // `LocalMinimumInteractiveComponentSize` override around its
            // search / gadgets / atom trio.
            HStack(spacing: 0) {
                if controls.contains(.gadgets) {
                    gadgetsButton
                }
                if controls.contains(.cheffy) {
                    cheffyButton
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
    }

    /// Second entry to Cheffy (the first is My Kitchen's Intelligence menu):
    /// same gate, same `showCheffy` cover — hosted at the root so it presents
    /// from either tab. `CheffyIcon` rather than the generic sparkle: it is
    /// vector-drawn for 24–88 pt so it is crisp at 30, and on the Recipes bar
    /// the sparkle means the AI-tools *menu*, not Cheffy specifically.
    private var cheffyButton: some View {
        Button {
            showCheffy = true
        } label: {
            CheffyIcon(size: FeedTopBarLayout.cheffyGlyphSize)
                .frame(width: FeedTopBarLayout.cheffyTargetSize, height: FeedTopBarLayout.cheffyTargetSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Cheffy")
        .accessibilityIdentifier("feed-cheffy-entry")
    }

    /// Gadgets (timers) straight from the bar, drawn with the egg-timer
    /// artwork (Android's Gadgets glyph) and sitting in the same actions
    /// group Android puts it in. It opens the same sheet the drawer's
    /// Gadgets row does — that was three taps deep, which is three too many
    /// with something on the hob. The filled cut shows while the sheet is
    /// up, mirroring the web header's active weight.
    private var gadgetsButton: some View {
        Button {
            showCookingUtilitiesSheet = true
        } label: {
            Image(showCookingUtilitiesSheet ? "ZapNavGadgetsFill" : "ZapNavGadgets")
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(height: FeedTopBarLayout.gadgetsGlyphSize)
                .foregroundStyle(Color.wispOnSurfaceVariant)
                .frame(width: FeedTopBarLayout.gadgetsTargetSize,
                       height: FeedTopBarLayout.gadgetsTargetSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Gadgets")
        .accessibilityIdentifier("feed-gadgets-entry")
    }

    private var profileAvatar: some View {
        Button {
            openDrawer()
        } label: {
            CachedAvatarView(url: viewModel.userProfile?.picture, size: 32)
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("feed-avatar")
    }

    /// Cycles the feed's client-side content filter: ALL → notes →
    /// gallery → polls → ALL. Icon reflects the active filter. While
    /// any non-default filter is active the icon picks up the primary
    /// tint so it's obvious the feed is filtered. Mirrors Wisp Android's
    /// `ContentFilter` toggle next to the feed selector — see
    /// barrydeen/wisp commit a6a4a4a for the cross-platform shape.
    private var contentFilterButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.15)) {
                viewModel.cycleContentFilter()
            }
        } label: {
            Image(systemName: viewModel.contentFilter.iconName)
                .font(.system(size: 17, weight: .medium))
                .foregroundStyle(
                    viewModel.contentFilter == .all
                        ? AnyShapeStyle(.secondary)
                        : AnyShapeStyle(Color.wispPrimary)
                )
                .frame(width: 32, height: 32)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Content filter — \(viewModel.contentFilter.rawValue)")
    }

    /// Feed picker. OnlyFood leads, then a divider, then the rest in
    /// Android's order (unified-feed §2.3).
    private var feedPicker: some View {
        Menu {
            if FeatureFlags.freshFeedEnabled {
                Button {
                    viewModel.selectFresh()
                } label: {
                    Label("Fresh", systemImage: viewModel.currentKind == .fresh ? "checkmark" : "sparkles")
                }
            }

            Button {
                viewModel.selectOnlyFood()
            } label: {
                Label("OnlyFood", systemImage: viewModel.currentKind == .onlyFood ? "checkmark" : "leaf")
            }

            Divider()

            Button {
                viewModel.selectFollows()
            } label: {
                Label("Follows", systemImage: viewModel.currentKind == .follows ? "checkmark" : "person.2")
            }

            Button {
                viewModel.selectExtendedNetwork()
            } label: {
                Label(
                    "Extended Network",
                    systemImage: viewModel.currentKind == .extendedNetwork
                        ? "checkmark"
                        : "point.3.connected.trianglepath.dotted"
                )
            }

            if settings.showsLiveContent {
                Button {
                    viewModel.selectLiveVideo()
                } label: {
                    Label("Live Video", systemImage: viewModel.currentKind == .liveVideo
                        ? "checkmark"
                        : "dot.radiowaves.left.and.right")
                }
            }

            Button {
                feedPath.append(TrendingFeedRoute())
            } label: {
                Label("Trending", systemImage: "flame")
            }

            Button {
                showRelayPicker = true
            } label: {
                let active: Bool = {
                    switch viewModel.currentKind {
                    case .onlyFood, .follows, .extendedNetwork, .liveVideo, .fresh: return false
                    case .relay, .relaySet: return true
                    }
                }()
                Label("Relay", systemImage: active ? "checkmark" : "antenna.radiowaves.left.and.right")
            }

            Button {
                showHashtagSets = true
            } label: {
                Label("Hashtags", systemImage: "number")
            }

            Button {
                showLists = true
            } label: {
                Label("Lists", systemImage: "list.bullet")
            }
        } label: {
            HStack(spacing: 4) {
                // Tail truncation at 140pt, as Android (`widthIn(max = 140.dp)`
                // + Ellipsis); `.middle` mangled relay hostnames.
                Text(viewModel.currentKind.displayName)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: 140)
                Image(systemName: "chevron.down")
                    .font(.system(size: 10, weight: .semibold))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 6)
            .background(Color.wispSurfaceVariant.opacity(0.5), in: RoundedRectangle(cornerRadius: 20))
            .foregroundStyle(Color.primary)
        }
        .accessibilityIdentifier("feed-picker")
    }

    // MARK: - Feed Content

    private var emptyStateTitle: String {
        // When a content filter is engaged and the underlying feed has
        // events (just none of the active type), use the filter-specific
        // caption — saying "No posts yet" while the user is staring at
        // a filtered view is misleading. The base-state titles below
        // apply when the raw feed itself is still empty.
        if viewModel.contentFilter != .all && !viewModel.events.isEmpty {
            return viewModel.contentFilter.emptyStateCaption
        }
        switch viewModel.currentKind {
        case .onlyFood: return "No food posts yet"  // unreachable: OnlyFood renders `onlyFoodBody`
        case .liveVideo: return "No one is streaming right now"  // unreachable: liveVideo renders `LiveVideoFeedView`
        case .fresh: return "Nothing fresh yet"  // unreachable: Fresh renders `freshBody`
        case .follows: return "No posts yet"
        case .relay: return "Connecting…"
        case .relaySet: return "Connecting…"
        case .extendedNetwork:
            return SocialGraphCache.load(pubkey: keypair.pubkey) == nil
                ? "No extended network yet"
                : "Connecting…"
        }
    }

    private var emptyStateSubtitle: String {
        switch viewModel.currentKind {
        case .onlyFood:
            return "Pull down to refresh."  // unreachable: OnlyFood renders `onlyFoodBody`
        case .liveVideo:
            return ""  // unreachable: liveVideo renders `LiveVideoFeedView`
        case .fresh:
            return ""  // unreachable: Fresh renders `freshBody`
        case .follows:
            return "Follow some people to see their posts here"
        case .relay(let url):
            return "Waiting for events from \(URL(string: url)?.host ?? url)."
        case .relaySet(let set):
            return "Waiting for events across \(set.relays.count) relay\(set.relays.count == 1 ? "" : "s")."
        case .extendedNetwork:
            if SocialGraphCache.load(pubkey: keypair.pubkey) == nil {
                return "Compute your social graph to see posts from accounts followed by your follows."
            }
            return "Waiting for events from your extended network."
        }
    }

    @ViewBuilder
    private var emptyStateExtraAction: some View {
        switch viewModel.currentKind {
        case .extendedNetwork where SocialGraphCache.load(pubkey: keypair.pubkey) == nil:
            emptyStateActionButton("Compute Now") { showSocialGraph = true }
        case .onlyFood, .follows, .relay, .relaySet, .extendedNetwork, .liveVideo, .fresh:
            EmptyView()
        }
    }

    private func emptyStateActionButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 24)
                .padding(.vertical, 10)
                .background(Color.wispPrimary, in: RoundedRectangle(cornerRadius: 12))
                .foregroundStyle(.white)
        }
        .padding(.top, 8)
    }

    @ViewBuilder
    private var relayFeedStatusBanner: some View {
        switch viewModel.currentKind {
        case .follows, .onlyFood, .liveVideo, .fresh:
            EmptyView()
        case .relay, .relaySet, .extendedNetwork:
            switch viewModel.relayFeedStatus {
            case .idle, .streaming:
                EmptyView()
            case .connecting:
                statusBanner(text: "Connecting…", color: .secondary)
            case .noEvents:
                statusBanner(text: "No events received yet", color: .orange)
            case .timedOut:
                statusBanner(text: "Connection timed out", color: .red)
            case .connectionFailed(let msg):
                statusBanner(text: msg, color: .red)
            }
        }
    }

    private func statusBanner(text: String, color: Color) -> some View {
        HStack(spacing: 8) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text(text).font(.caption)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
        .background(Color.wispSurfaceVariant.opacity(0.4))
    }

    /// One surface, two bodies (unified feed PR 2). OnlyFood renders
    /// `OnlyFoodFeedViewModel`'s list; every other kind renders the general
    /// feed. Affordances stay with their body: the relay-status banner, the
    /// live-now strip, the new-posts pill and the content filter belong to
    /// the general feed; OnlyFood has its own loading / empty / relay-miss
    /// states. Both share the top bar, the picker and `feedPath`.
    ///
    /// Every body stays mounted once shown (`KeptMountedFeedBodies`, keyed
    /// by `FeedTabRouting.Body`, §7):
    /// a `@ViewBuilder` switch here tore down OnlyFood's `ScrollView` on
    /// every kind change, and its notes — kept by the view model — came back
    /// scrolled to the top.
    @ViewBuilder
    private var feedContent: some View {
        let active = FeedTabRouting.body(for: viewModel.currentKind)
        KeptMountedFeedBodies(active: active) { key in
            switch key {
            case .onlyFood:
                onlyFoodBody
            case .general:
                VStack(spacing: 0) {
                    relayFeedStatusBanner
                    feedBody
                }
            case .liveVideo:
                LiveVideoFeedView(
                    isActive: active == .liveVideo,
                    onSelect: { stream in
                        feedPath.append(LiveStreamRoute(
                            aTagValue: stream.aTagValue,
                            hostPubkey: stream.activity.hostPubkey,
                            dTag: stream.activity.dTag,
                            relayHints: stream.activity.relayHints
                        ))
                    },
                    onRefresh: { viewModel.refreshLiveDiscovery() }
                )
            case .fresh:
                freshBody
            }
        }
    }

    /// The Memories teaser for the top slot of either feed body. Independent
    /// of feed contents, so it is mounted in the non-list states too (an empty
    /// or fully-filtered feed must still expose it — Copilot, PR #87); the card
    /// itself renders nothing on a day with no memories.
    @ViewBuilder
    private var memoriesTeaser: some View {
        if FeedTabRouting.showsMemoriesTeaser(for: viewModel.currentKind) {
            MemoriesCard(pubkey: keypair.pubkey, onOpen: { showMemories = true })
        }
    }

    // MARK: - OnlyFood body (moved from the deleted OnlyFoodFeedView)

    /// Four states plus the list: loading, relay miss, WoT hid everything,
    /// genuine empty — one truth table in
    /// `OnlyFoodFeedViewModel.displayState(wotEnabled:)`. The WoT branch is
    /// gated on the LIVE toggle (§4), so a stale count from a now-disabled
    /// filter can never claim posts were hidden.
    @ViewBuilder
    private var onlyFoodBody: some View {
        switch onlyfoodFeedVM.displayState(wotEnabled: safetyPrefs.onlyFoodWotEnabled) {
        case .loading:
            onlyFoodLoadingState
        case .relayMiss:
            VStack(spacing: 0) { memoriesTeaser; onlyFoodErrorState }
        case .wotHidden(let count):
            VStack(spacing: 0) { memoriesTeaser; onlyFoodWotHiddenState(count: count) }
        case .empty:
            VStack(spacing: 0) { memoriesTeaser; onlyFoodEmptyState }
        case .list:
            onlyFoodList
        }
    }

    /// The web-of-trust filter dropped everything the load accepted (§4,
    /// Android `FeedScreen`'s OnlyFood branch). "Show all" flips the toggle
    /// off; the toggle's change notification reloads the feed.
    private func onlyFoodWotHiddenState(count: Int) -> some View {
        VStack(spacing: 12) {
            Spacer()
            Text("🍳")
                .font(.system(size: 40))
            Text("\(count) \(count == 1 ? "post" : "posts") hidden by your web-of-trust filter")
                .font(AppFont.bodyLarge)
                .foregroundStyle(Color.wispOnSurfaceVariant)
                .multilineTextAlignment(.center)
            Button("Show all") {
                safetyPrefs.onlyFoodWotEnabled = false
            }
            .buttonStyle(.borderedProminent)
            .padding(.top, 4)
            Button("Go to social graph") {
                showSocialGraph = true
            }
            .buttonStyle(.bordered)
            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .refreshable { await onlyfoodFeedVM.refreshAndWait() }
        .accessibilityLabel("\(count) \(count == 1 ? "post" : "posts") hidden by your web-of-trust filter")
    }

    private var onlyFoodLoadingState: some View {
        VStack(spacing: 16) {
            ProgressView()
            Text("Loading food posts\u{2026}")
                .font(.subheadline)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .accessibilityLabel("Fetching food posts")
    }

    /// Genuine empty: EOSE arrived and nothing was accepted.
    private var onlyFoodEmptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Text("🍳")
                .font(.system(size: 40))
            Text("No food posts yet")
                .font(AppFont.bodyLarge)
                .foregroundStyle(Color.wispOnSurfaceVariant)
            Text("Pull down to refresh.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .refreshable { await onlyfoodFeedVM.refreshAndWait() }
        .accessibilityLabel("No food posts yet")
    }

    /// Relay miss (timeout / dropped send / connect fail). Must not reuse
    /// the genuine-empty copy — a down search relay is not "no food posts."
    private var onlyFoodErrorState: some View {
        VStack(spacing: 8) {
            Spacer()
            Text("Couldn't reach the food feed")
                .font(AppFont.bodyLarge)
                .foregroundStyle(Color.wispOnSurface)
                .multilineTextAlignment(.center)
            Text("Pull down to retry.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(.horizontal, 32)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .refreshable { await onlyfoodFeedVM.refreshAndWait() }
        .accessibilityLabel("Couldn't reach the food feed")
    }

    private var onlyFoodList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    // Same anchor as the general feed so a feed-tab re-tap
                    // scrolls this list to the top too.
                    Color.clear.frame(height: 0).id("feedTop")
                    // Memories teaser, same slot on both bodies
                    // (`FeedTabRouting.showsMemoriesTeaser` — the OnlyFood
                    // inconsistency is deliberate and documented there).
                    memoriesTeaser
                    ForEach(Array(onlyfoodFeedVM.notes.enumerated()), id: \.element.id) { index, event in
                        PostCardView(
                            event: event,
                            profile: onlyfoodFeedVM.profiles[event.pubkey],
                            profiles: onlyfoodFeedVM.profiles,
                            engagement: nil,
                            onProfileTap: { pubkey in
                                feedPath.append(ProfileRoute(pubkey: pubkey))
                            },
                            onNoteTap: { eventId in
                                feedPath.append(ThreadRoute(eventId: eventId, authorPubkey: event.pubkey))
                            },
                            onHashtagTap: { tag in
                                feedPath.append(HashtagFeedRoute(tag: tag))
                            }
                        )
                        .equatable()
                        // Same programmatic push as the general feed (not a
                        // NavigationLink wrapper): the link's press gesture
                        // loses races against the inner avatar / action-bar /
                        // link buttons, so taps on empty card space needed
                        // two presses. One tap behavior across the surface.
                        .contentShape(Rectangle())
                        .onTapGesture {
                            ArticleTapRouting.appendCardTap(to: &feedPath, event: event)
                        }
                        .onAppear {
                            engagementRepo.markVisible(event: event)
                            MediaLookaheadPrefetcher.shared.noteAppeared(
                                eventId: event.id,
                                in: onlyfoodFeedVM.notes,
                                profiles: onlyfoodFeedVM.profiles
                            )
                            onlyfoodFeedVM.loadMoreIfNeeded(
                                currentIndex: index,
                                total: onlyfoodFeedVM.notes.count
                            )
                        }
                        .onDisappear {
                            engagementRepo.markInvisible(event: event)
                        }
                        Divider().overlay(Color.wispSurfaceVariant.opacity(0.3))
                    }
                    if onlyfoodFeedVM.isPaging {
                        ProgressView()
                            .padding(16)
                            .frame(maxWidth: .infinity)
                    }
                }
                // Finds this body's UIScrollView so a restore tap can stop a fling.
                .background(FeedScrollStopperAnchor(stopper: onlyFoodBarsScroll.stopper))
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .refreshable { await onlyfoodFeedVM.refreshAndWait() }
            // One phase observer feeds the FAB fade, §7's drag / settled
            // bits and the chrome detector's user-driven bit.
            .onScrollPhaseChange { _, newPhase in
                onlyFoodFollow.scrollPhase(newPhase)
                onlyFoodBarsScroll.scrollPhase(newPhase)
                switch newPhase {
                case .tracking, .interacting:
                    feedFabOpacity = 0.35
                case .decelerating, .animating:
                    feedFabOpacity = 0.75
                case .idle:
                    feedFabOpacity = 1.0
                @unknown default:
                    feedFabOpacity = 1.0
                }
            }
            // §7's at-the-very-top bit. The transform is one comparison per
            // scroll event; the action runs only when the bit flips.
            .onScrollGeometryChange(for: Bool.self) { geo in
                geo.contentOffset.y <= 0
            } action: { _, atTop in
                onlyFoodFollow.atTop(atTop)
            }
            // Chrome auto-hide: the one per-frame read, into a detector
            // SwiftUI does not track; only a flipped verdict writes state.
            // The offset is adjusted by the content inset so "0" is the
            // very top (SwiftUI reports rest-at-top as -inset).
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.contentOffset.y + geo.contentInsets.top
            } action: { _, offsetY in
                applyFeedBarsVerdict(onlyFoodBarsScroll.offsetChanged(offsetY))
            }
            // Re-pin to the newest note when the head changes while
            // following: refresh, resume, the optimistic self-insert. A user
            // who dragged away is left where they are (their own new post
            // included).
            .onChange(of: onlyfoodFeedVM.notes.first?.id) { _, _ in
                if onlyFoodFollow.shouldRepinOnHeadChange() {
                    scheduleRepin(
                        pending: $onlyFoodRepinPending,
                        forced: false,
                        follows: { onlyFoodFollow.shouldRepinOnHeadChange() },
                        proxy: proxy
                    )
                }
            }
            .onChange(of: feedScrollToTopTrigger) { _, _ in
                onlyFoodFollow.follow()
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo("feedTop", anchor: .top)
                }
            }
        }
    }

    // MARK: - Fresh (behind FeatureFlags.freshFeedEnabled)

    /// Fresh's list: the optimistic own post, the posts with the last-visit
    /// divider, then the caught-up card and the recipe row once the free
    /// window is exhausted. Live posts wait behind the "N new posts" pill.
    @ViewBuilder
    private var freshBody: some View {
        if freshFeedVM.isLoading && freshFeedVM.posts.isEmpty {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .accessibilityLabel("Loading Fresh")
        } else if freshFeedVM.showsFailureMessage {
            freshMessage("Couldn't reach Fresh", detail: "Pull down to retry.")
        } else if freshFeedVM.showsEmptyMessage {
            freshMessage("Nothing fresh yet", detail: "Pull down to refresh.")
        } else {
            freshList
        }
    }

    private func freshMessage(_ title: String, detail: String) -> some View {
        ScrollView {
            VStack(spacing: 8) {
                memoriesTeaser
                Text("🍳")
                    .font(.system(size: 40))
                    .padding(.top, 64)
                Text(title)
                    .font(AppFont.bodyLarge)
                    .foregroundStyle(Color.wispOnSurfaceVariant)
                Text(detail)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: FreshFeedLayout.maxContentWidth)
            .frame(maxWidth: .infinity)
        }
        .refreshable { await freshFeedVM.refreshAndWait() }
        .accessibilityLabel(title)
    }

    private func freshCard(_ event: NostrEvent) -> some View {
        PostCardView(
            event: event,
            profile: freshFeedVM.profiles[event.pubkey],
            profiles: freshFeedVM.profiles,
            engagement: nil,
            onProfileTap: { pubkey in
                feedPath.append(ProfileRoute(pubkey: pubkey))
            },
            onNoteTap: { eventId in
                feedPath.append(ThreadRoute(eventId: eventId, authorPubkey: event.pubkey))
            },
            onHashtagTap: { tag in
                feedPath.append(HashtagFeedRoute(tag: tag))
            }
        )
        .equatable()
        .contentShape(Rectangle())
        .onTapGesture {
            ArticleTapRouting.appendCardTap(to: &feedPath, event: event)
        }
    }

    /// A special card (`FeatureFlags.freshSpecialsEnabled`): the recipe box
    /// shows the recipe as a normal post card; a spotlight's posts open their
    /// thread and carry their own Report / Block menu.
    @ViewBuilder
    private func freshSpecialCard(_ special: FreshSpecial) -> some View {
        switch special {
        case .recipe(let recipe):
            FreshRecipeBoxCard { freshCard(recipe) }
        case .spotlight(let topic, let posts):
            FreshSpotlightCard(
                topic: topic,
                posts: posts,
                profiles: freshFeedVM.profiles,
                me: freshFeedVM.pubkey,
                onPostTap: { event in
                    // A preview can hold long-form: recipe or article reader,
                    // as the feed's own cards route it.
                    ArticleTapRouting.appendCardTap(to: &feedPath, event: event)
                },
                onProfileTap: { pubkey in
                    feedPath.append(ProfileRoute(pubkey: pubkey))
                }
            )
        }
    }

    private var freshList: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    Color.clear.frame(height: 0).id("feedTop")
                    memoriesTeaser
                    // Optimistic own post, as on the general feed: shows the
                    // moment Post is tapped and gives way to the published
                    // event (`FreshFeedViewModel.insertOwnPublished`).
                    if let pending = PendingPostStore.shared.pending,
                       !PendingPostStore.shared.pendingIsReply,
                       FreshFeedViewModel.showsPendingRow(kind: pending.event.kind) {
                        PendingPostRow(pending: pending)
                            .padding(.vertical, 4)
                    }
                    ForEach(Array(freshFeedVM.rows.enumerated()), id: \.element.stableId) { index, row in
                        switch row {
                        case .row(let item):
                            switch item.content {
                            case .post(let event):
                                freshCard(event)
                                    .onAppear {
                                        engagementRepo.markVisible(event: event)
                                        freshFeedVM.postAppeared(rowIndex: index)
                                    }
                                    .onDisappear { engagementRepo.markInvisible(event: event) }
                            case .card(let key, let special):
                                freshSpecialCard(special)
                                    .onAppear { freshFeedVM.cardAppeared(key: key) }
                            }
                            Divider().overlay(Color.wispSurfaceVariant.opacity(0.3))
                        case .divider(let newCount):
                            FreshNewSinceDivider(newCount: newCount)
                        }
                    }
                    if freshFeedVM.isPaging {
                        ProgressView().padding(16).frame(maxWidth: .infinity)
                    }
                    if freshFeedVM.finishLine.caughtUp {
                        FreshCaughtUpCard()
                    }
                    if freshFeedVM.finishLine.recipeRow && !freshFeedVM.recipePicks.isEmpty {
                        FreshRecipeRow(recipes: freshFeedVM.recipePicks)
                    }
                }
                // Finds this body's UIScrollView so a restore tap can stop a fling.
                .background(FeedScrollStopperAnchor(stopper: freshBarsScroll.stopper))
                // Readable width on iPad, centred (no effect on iPhone).
                .frame(maxWidth: FreshFeedLayout.maxContentWidth)
                .frame(maxWidth: .infinity)
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .refreshable { await freshFeedVM.refreshAndWait() }
            .onScrollPhaseChange { _, newPhase in
                freshBarsScroll.scrollPhase(newPhase)
                switch newPhase {
                case .tracking, .interacting: feedFabOpacity = 0.35
                case .decelerating, .animating: feedFabOpacity = 0.75
                case .idle: feedFabOpacity = 1.0
                @unknown default: feedFabOpacity = 1.0
                }
            }
            // Chrome auto-hide — same detector wiring as the other bodies.
            .onScrollGeometryChange(for: CGFloat.self) { geo in
                geo.contentOffset.y + geo.contentInsets.top
            } action: { _, offsetY in
                applyFeedBarsVerdict(freshBarsScroll.offsetChanged(offsetY))
            }
            .onChange(of: feedScrollToTopTrigger) { _, _ in
                withAnimation(.easeInOut(duration: 0.3)) {
                    proxy.scrollTo("feedTop", anchor: .top)
                }
            }
            .overlay(alignment: .top) {
                // Live posts wait here; the list never moves on its own.
                // Tap: scroll to the top and insert them. Close: hide the
                // pill until more arrive (the posts keep waiting).
                Group {
                    if freshFeedVM.showsNewPostsPill {
                        NewPostsPill(
                            count: freshFeedVM.newPostsCount,
                            onTap: {
                                freshFeedVM.showNewPosts()
                                withAnimation(.easeInOut(duration: 0.3)) {
                                    proxy.scrollTo("feedTop", anchor: .top)
                                }
                            },
                            onDismiss: {
                                withAnimation(.easeInOut(duration: 0.2)) {
                                    freshFeedVM.dismissNewPostsPill()
                                }
                            }
                        )
                        .padding(.top, 8)
                        .transition(.move(edge: .top).combined(with: .opacity))
                        .accessibilityIdentifier("fresh-new-posts-pill")
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: freshFeedVM.showsNewPostsPill)
            }
        }
    }

    private var feedBody: some View {
        Group {
            if viewModel.isLoading && viewModel.events.isEmpty {
                VStack(spacing: 16) {
                    ProgressView()
                    Text("Loading your feed\u{2026}")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if viewModel.filteredEvents.isEmpty {
                // Empty / fully-filtered feed still exposes the teaser.
                VStack(spacing: 0) {
                    memoriesTeaser
                    VStack(spacing: 16) {
                        Image(systemName: "text.bubble")
                            .font(.system(size: 48))
                            .foregroundStyle(.secondary)
                        Text(emptyStateTitle)
                            .font(.headline)
                            .foregroundStyle(.secondary)
                        Text(emptyStateSubtitle)
                            .font(.subheadline)
                            .foregroundStyle(.tertiary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal)
                        emptyStateExtraAction
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            } else {
                ScrollViewReader { feedProxy in
                ScrollView {
                    LazyVStack(spacing: 0) {
                        // Anchor for tap-Home-on-Home → scroll-to-top. Zero-height
                        // so it doesn't reserve layout space.
                        Color.clear.frame(height: 0).id("feedTop")
                        // Memories teaser (`FeedTabRouting.showsMemoriesTeaser`).
                        memoriesTeaser
                        // Iterating events directly with `id: \.id` keeps row
                        // identity stable when the array shifts (new posts
                        // prepended). The previous `Array(events.enumerated())`
                        // wrapper changed every row's underlying tuple
                        // identity on every prepend, forcing SwiftUI to
                        // re-instantiate every visible PostCardView.
                        // `filteredEvents` applies the content-filter
                        // toggle (`viewModel.contentFilter`). Identity is
                        // still `\.id` so row reuse is unaffected by the
                        // filter swap — flipping the filter dissolves
                        // rows rather than tearing down PostCardView
                        // state. Load-more uses index in the filtered
                        // list so reaching the bottom of what the user
                        // sees triggers a fetch even when the underlying
                        // `events` list is much longer (most events
                        // were rejected by the filter).
                        let visible = viewModel.filteredEvents
                        // Optimistic post row — appears the instant the user
                        // taps Post in the composer and dissolves when the
                        // real published event arrives via the existing
                        // `.nostrEventPublished` observer on FeedViewModel
                        // (which inserts the event into `visible` above this
                        // pending row in the same render). See PendingPostStore.
                        // Gate on `!pendingIsReply` so the home feed never
                        // shows a reply that belongs to a thread view.
                        if let pending = PendingPostStore.shared.pending,
                           !PendingPostStore.shared.pendingIsReply {
                            PendingPostRow(pending: pending)
                                .padding(.vertical, 4)
                        }
                        // Precompute the last-5 ids once per body eval so each
                        // row's onAppear is an O(1) Set lookup instead of an
                        // O(n) `firstIndex` scan (which made deep scroll O(n²)).
                        let loadMoreTriggerIds = Set(visible.suffix(5).map(\.id))
                        ForEach(visible, id: \.id) { event in
                            PostCardView(
                                event: event,
                                profile: viewModel.profiles[event.pubkey],
                                profiles: viewModel.profiles,
                                engagement: nil,
                                onProfileTap: { pubkey in
                                    Task { await viewModel.requestProfileIfNeeded(pubkey) }
                                    feedPath.append(ProfileRoute(pubkey: pubkey))
                                },
                                onNoteTap: { eventId in
                                    feedPath.append(ThreadRoute(eventId: eventId, authorPubkey: event.pubkey))
                                },
                                onHashtagTap: { tag in
                                    feedPath.append(HashtagFeedRoute(tag: tag))
                                }
                            )
                            // Skip re-rendering rows whose inputs are unchanged
                            // (the LazyVStack re-invokes this builder with fresh
                            // closures on every scroll tick). See PostCardView ==.
                            .equatable()
                            // Programmatic push instead of wrapping the card in a
                            // NavigationLink — the link's press gesture loses races
                            // against the inner avatar / action-bar / link buttons,
                            // so taps on empty card space frequently needed two
                            // presses to fire. Inner Buttons still capture their
                            // own taps before this gesture runs.
                            .contentShape(Rectangle())
                            .onTapGesture {
                                ArticleTapRouting.appendCardTap(to: &feedPath, event: event)
                            }
                            .onAppear {
                                engagementRepo.markVisible(event: event)
                                // Warm media (images / GIF bytes / posters /
                                // avatars) for the next ~10 rows so they're
                                // decoded before they scroll in. O(1) per
                                // appear (internally cached index map).
                                MediaLookaheadPrefetcher.shared.noteAppeared(
                                    eventId: event.id,
                                    in: visible,
                                    profiles: viewModel.profiles
                                )
                                if loadMoreTriggerIds.contains(event.id) {
                                    // Routes Follows → disk-replay scroll-back,
                                    // relay/extended → relay loadMore.
                                    viewModel.loadOlder()
                                }
                            }
                            .onDisappear {
                                engagementRepo.markInvisible(event: event)
                            }
                            Divider()
                                .overlay(Color.wispSurfaceVariant.opacity(0.3))
                        }
                        // Defensively strip any ambient animation from row
                        // diffs so a late-arriving event merged into
                        // `viewModel.events` can't ride a sibling animation
                        // transaction (audio-player slide, new-posts-pill
                        // toggle, etc.) and visibly "float down" from its
                        // insertion index into its sorted position. The
                        // upstream `withTransaction(animation: nil)` around
                        // `events = ...` in `flushPendingInserts` doesn't
                        // carry across the `@Observable` render-pass
                        // boundary; this is the last line of defense.
                        .transaction { $0.animation = nil }
                    }
                    // Finds this body's UIScrollView so a restore tap can stop a fling.
                    .background(FeedScrollStopperAnchor(stopper: generalBarsScroll.stopper))
                }
                // Anchor at the top on first mount so the feed never appears
                // scrolled down after a cold launch or a content reset.
                .defaultScrollAnchor(.top)
                // Keep the feed's layout stable when a composer raises the
                // keyboard — without this the safe-area shrink reflows the
                // LazyVStack and recycles rows. Parity with every other feed
                // (Search, Hashtag, Trending, NoteList, PeopleList, Thread).
                .ignoresSafeArea(.keyboard, edges: .bottom)
                .refreshable { await viewModel.refresh() }
                // One phase observer feeds the FAB fade, §7's drag / settled
                // bits and the chrome detector's user-driven bit.
                .onScrollPhaseChange { _, newPhase in
                    generalFollow.scrollPhase(newPhase)
                    generalBarsScroll.scrollPhase(newPhase)
                    switch newPhase {
                    case .tracking, .interacting:
                        feedFabOpacity = 0.35
                    case .decelerating, .animating:
                        feedFabOpacity = 0.75
                    case .idle:
                        feedFabOpacity = 1.0
                    @unknown default:
                        feedFabOpacity = 1.0
                    }
                }
                // Drive the new-posts hold flag from the live scroll offset.
                // 8pt slop covers rubber-band overshoot at the top so we
                // don't flicker the pill on/off while the user is parked
                // there. The same read yields §7's no-slop at-top bit; the
                // action runs only when either bit flips.
                .onScrollGeometryChange(for: FeedTopState.self) { geo in
                    FeedTopState(offsetY: geo.contentOffset.y)
                } action: { _, top in
                    feedAtTop = top.nearTop
                    viewModel.setHoldNewPosts(!top.nearTop)
                    generalFollow.atTop(top.atTop)
                }
                // Chrome auto-hide: the one per-frame read, into a detector
                // SwiftUI does not track; only a flipped verdict writes state.
                // The offset is adjusted by the content inset so "0" is the
                // very top (SwiftUI reports rest-at-top as -inset).
                .onScrollGeometryChange(for: CGFloat.self) { geo in
                    geo.contentOffset.y + geo.contentInsets.top
                } action: { _, offsetY in
                    applyFeedBarsVerdict(generalBarsScroll.offsetChanged(offsetY))
                }
                // Re-pin to the newest event when the head changes while
                // following (the initial fill, live prepends at the top).
                // Away from the top, live events are held in the pill, so
                // the head does not move under a reading user.
                .onChange(of: viewModel.events.first?.id) { _, _ in
                    if generalFollow.shouldRepinOnHeadChange() {
                        scheduleRepin(
                            pending: $generalRepinPending,
                            forced: false,
                            follows: { generalFollow.shouldRepinOnHeadChange() },
                            proxy: feedProxy
                        )
                    }
                }
                .onChange(of: feedScrollToTopTrigger) { _, _ in
                    generalFollow.follow()
                    withAnimation(.easeInOut(duration: 0.3)) {
                        feedProxy.scrollTo("feedTop", anchor: .top)
                    }
                }
                // An actual picker selection of a general kind (§7).
                .onChange(of: generalRepinTrigger) { _, _ in
                    feedProxy.scrollTo("feedTop", anchor: .top)
                }
                .overlay(alignment: .top) {
                    // Animation modifier scoped INSIDE the overlay so the pill's
                    // enter/exit transition fires, but the row LazyVStack above
                    // is not part of the same value-scoped transaction. Hoisting
                    // this onto the ScrollView caused stragglers from a sorted
                    // insert to visibly "float down" whenever pendingNewCount
                    // toggled in the same frame as a merge.
                    Group {
                        if viewModel.pendingNewCount > 0 && !feedAtTop {
                            NewPostsPill(
                                count: viewModel.pendingNewCount,
                                onTap: {
                                    generalFollow.follow()
                                    viewModel.applyPendingNewPosts()
                                    // Forced: the pill is explicit intent, so
                                    // it scrolls even if the merge did not
                                    // move the head. The head-change observer
                                    // coalesces into this one scroll.
                                    scheduleRepin(
                                        pending: $generalRepinPending,
                                        forced: true,
                                        follows: { generalFollow.shouldRepinOnHeadChange() },
                                        proxy: feedProxy
                                    )
                                },
                                onDismiss: {
                                    withAnimation(.easeInOut(duration: 0.2)) {
                                        viewModel.dismissPendingNewPosts()
                                    }
                                }
                            )
                            .padding(.top, 8)
                            .opacity(feedFabOpacity)
                            .animation(.easeInOut(duration: 0.2), value: feedFabOpacity)
                            .transition(.move(edge: .top).combined(with: .opacity))
                        }
                    }
                    .animation(.pillDropFast, value: viewModel.pendingNewCount > 0)
                }
                }
            }
        }
    }

    // MARK: - Bottom Bar

    /// Android `WispBottomBar` minus the raised wallet: icon only, no labels,
    /// 24pt glyphs (Feed 26pt, as Android bumps its flame to 24dp next to
    /// 21dp siblings), an 8pt amber unread dot on Messages and Notifications.
    /// Watch-only accounts get Android's read-only bar shape: Messages is
    /// dropped (it is drawer-gated for them today for the same reason).
    ///
    /// Chrome auto-hide: only the tab row collapses, top-anchored so it
    /// shrinks down into the home-indicator area; the hairline above it and
    /// the home-indicator reserve below it (painted by `mainShell`'s
    /// `wispBackground`, the bar's own color) stay put — Android's
    /// `AnimatedVisibility` around the row alone, nav-inset spacer outside
    /// it. The watch-only bar is the same view, so it collapses the same.
    private var bottomBar: some View {
        VStack(spacing: 0) {
            FeedBarsLayout.hairline
            CollapsingBar(visible: bottomBarVisible, anchor: .top) {
                tabRow
            }
        }
        // Test hook — see the header chrome's comment.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("feed-bottom-chrome")
        .accessibilityValue(bottomBarVisible ? "up" : "down")
    }

    /// Only the feed tab's root list hides the tab bar. Every other tab, and
    /// anything pushed on the feed stack, keeps it mounted and visible — so
    /// leaving the feed mid-scroll shows the bar again on arrival (Android's
    /// `currentRoute != FEED || barsVisible`).
    private var bottomBarVisible: Bool {
        selectedTab != .feed || !feedPath.isEmpty || viewModel.barsVisible
    }

    private var tabRow: some View {
        HStack {
            ForEach(BottomTab.bottomBarCases(watchOnly: isWatchOnly), id: \.self) { tab in
                Button {
                    if selectedTab == tab {
                        popToRoot(tab)
                    } else {
                        selectedTab = tab
                    }
                } label: {
                    tab.glyph(selected: tab == selectedTab, zapping: isZapping(tab))
                        .frame(height: 30)
                        .frame(maxWidth: .infinity)
                        .overlay(alignment: .topTrailing) {
                            if hasUnreadBadge(tab) {
                                Circle()
                                    .fill(BottomTab.unreadDotColor(isDark: theme.isDark))
                                    .frame(width: 8, height: 8)
                                    .offset(x: -10, y: 2)
                            }
                        }
                        .overlay { burstOverlay(tab) }
                }
                .foregroundStyle(tab == selectedTab ? Color.wispPrimary : .secondary)
                .accessibilityLabel(tab.title)
                .accessibilityIdentifier("tab-\(tab.rawValue)")
            }
        }
        .padding(.vertical, 10)
        .padding(.bottom, 2)
    }

    /// Android swaps the Notifications glyph to a bolt for the duration of
    /// the zap burst (`BottomBar.kt`), so the tab itself reads as "a zap just
    /// landed" even after the particles clear the icon.
    private func isZapping(_ tab: BottomTab) -> Bool {
        tab == .notifications && bursts.zapBurst
    }

    /// The zap burst hangs off the Notifications tab, as on Android. It
    /// draws well outside the 30pt glyph row, so it gets a fixed 120pt canvas
    /// that contributes no layout of its own — the overlay is measured by the
    /// glyph, and the canvas is free to spill past it.
    @ViewBuilder
    private func burstOverlay(_ tab: BottomTab) -> some View {
        if tab == .notifications {
            ZapBurstView(isActive: bursts.zapBurst, restartToken: bursts.zapGeneration)
                .frame(width: 120, height: 120)
                .allowsHitTesting(false)
        }
    }

    /// Android drives `hasUnreadMessages` / `hasUnreadNotifications` into the
    /// same `SideNavItem` dot; both badged tabs read the same way here.
    private func hasUnreadBadge(_ tab: BottomTab) -> Bool {
        switch tab {
        case .notifications: return notificationsVM.hasUnread
        case .messages: return messagesVM.hasUnread
        case .feed, .recipes, .search, .kitchen, .wallet: return false
        }
    }

    // MARK: - Helpers

    /// Chrome auto-hide: apply a detector verdict (`FeedBarsAutoHide`). A
    /// verdict that matches the bars is dropped here, so the per-frame path
    /// never writes the observable bit while the user keeps scrolling the
    /// same way. A real flip is deferred one tick like `setHoldNewPosts`'s
    /// merge: this runs inside `onScrollGeometryChange`, and reshaping the
    /// layout synchronously there — the header is a safe-area inset of the
    /// very scroll view reporting — risks the pass in flight. Animated as
    /// Android's 200ms expand / shrink plus crossfade.
    /// With "Hide bars while scrolling" off every verdict is dropped, so the
    /// bars never leave.
    private func applyFeedBarsVerdict(_ verdict: Bool?) {
        guard settings.autoHideFeedBars else { return }
        guard let verdict, verdict != viewModel.barsVisible else { return }
        Task { @MainActor in
            guard settings.autoHideFeedBars, verdict != viewModel.barsVisible else { return }
            withAnimation(.feedBarsCollapse) {
                viewModel.setBarsVisible(verdict)
            }
        }
    }

    /// Re-entering the feed root — from another tab, from a pushed thread,
    /// from the background — always starts with the bars up. Both detectors
    /// drop their baseline so the next offset event cannot hide them again
    /// off a stale delta.
    /// The restore chip's tap: bars up, keeping the detectors' baselines so
    /// the next scroll down hides them again from here.
    private func showFeedBars() {
        // A tap on the circle mid-fling must act like a tap on the list:
        // stop it (`FeedScrollStopper`); the detectors then hold off hiding until the next touch, so nothing
        // left of that gesture can take the bars down again.
        onlyFoodBarsScroll.restored()
        generalBarsScroll.restored()
        freshBarsScroll.restored()
        onlyFoodBarsScroll.stopper.stop()
        generalBarsScroll.stopper.stop()
        freshBarsScroll.stopper.stop()
        guard !viewModel.barsVisible else { return }
        withAnimation(.feedBarsCollapse) {
            viewModel.setBarsVisible(true)
        }
    }

    /// The restore control shows only on the feed root with the bars down.
    /// Watch-only accounts get it too — they have no FAB, but they lose the
    /// tab row all the same.
    private var showsFeedBarsRestore: Bool {
        selectedTab == .feed && feedPath.isEmpty && !viewModel.barsVisible && !drawerOpen
    }

    private var feedBarsRestoreChip: some View {
        FeedBarsRestoreChip(
            hasUnread: chromeHasUnread,
            unreadColor: BottomTab.unreadDotColor(isDark: theme.isDark),
            action: { showFeedBars() }
        )
    }

    /// One dot on the restore chip for whatever badged tab the collapsed row
    /// would be showing a dot on.
    private var chromeHasUnread: Bool {
        BottomTab.bottomBarCases(watchOnly: isWatchOnly).contains { hasUnreadBadge($0) }
    }

    private func showFeedBarsOnReentry() {
        onlyFoodBarsScroll.reset()
        generalBarsScroll.reset()
        freshBarsScroll.reset()
        guard !viewModel.barsVisible else { return }
        withAnimation(.feedBarsCollapse) {
            viewModel.setBarsVisible(true)
        }
    }

    /// §7 re-pin to `feedTop`, one run loop later and animated. Deferred so
    /// the LazyVStack has laid out the prepended rows before `feedTop` is
    /// resolved — against the pre-merge layout `scrollTo` only nudges by a
    /// single row's height (the new-posts pill learnt this first). Animated
    /// like the pill and the re-tap, so every route to the top looks the
    /// same. Coalesced per body: a pill tap whose merge also moves the head
    /// scrolls once, and the forced intent wins. The follow state is re-read
    /// at fire time, so a user who grabbed the list in between is not yanked.
    private func scheduleRepin(
        pending: Binding<Bool?>,
        forced: Bool,
        follows: @escaping () -> Bool,
        proxy: ScrollViewProxy
    ) {
        if let alreadyForced = pending.wrappedValue {
            if forced && !alreadyForced { pending.wrappedValue = true }
            return
        }
        pending.wrappedValue = forced
        DispatchQueue.main.async {
            let force = pending.wrappedValue ?? false
            pending.wrappedValue = nil
            guard force || follows() else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                proxy.scrollTo("feedTop", anchor: .top)
            }
        }
    }

    /// Tapping the already-selected tab pops its navigation stack back to the
    /// tab's root view. Mirrors the standard iOS tab-bar gesture.
    /// For Home, also bump `feedScrollToTopTrigger` — when the stack is already
    /// empty (already on the feed root) the path-clear is a no-op and only the
    /// scroll-to-top fires; when there's something pushed, the path-clear pops
    /// first and the scroll-to-top runs against the now-visible feed.
    private func popToRoot(_ tab: BottomTab) {
        switch tab {
        case .feed:
            FeedTabRouting.popFeedToRoot(
                kind: viewModel.currentKind,
                path: &feedPath,
                scrollToTopTrigger: &feedScrollToTopTrigger
            )
        case .recipes: recipesPath = NavigationPath()
        case .wallet: placeholderPath = NavigationPath()
        case .search: searchPath = NavigationPath()
        case .notifications: notificationsPath = NavigationPath()
        case .messages: messagesPath = NavigationPath()
        case .kitchen: kitchenPath = NavigationPath()
        }
    }

    @ViewBuilder
    /// `path` is the destination stack this view was pushed onto, so a
    /// nested hashtag tap (tapping another `#tag` inside a hashtag feed)
    /// pushes onto the same stack rather than always the Home feed's.
    private func hashtagFeedView(for route: HashtagFeedRoute, path: Binding<NavigationPath>) -> some View {
        if let tag = route.tag {
            HashtagFeedView(
                keypair: keypair,
                source: .single(tag),
                onProfileTap: { pk in
                    path.wrappedValue.append(ProfileRoute(pubkey: pk))
                },
                onNoteTap: { eid in
                    path.wrappedValue.append(ThreadRoute(eventId: eid, authorPubkey: nil))
                },
                onHashtagTap: { newTag in
                    path.wrappedValue.append(HashtagFeedRoute(tag: newTag))
                },
                onCardTap: { event in
                    ArticleTapRouting.appendCardTap(to: &path.wrappedValue, event: event)
                }
            )
        } else if let dTag = route.setDTag,
                  let set = hashtagSetRepo.hashtagSet(dTag: dTag) {
            HashtagFeedView(
                keypair: keypair,
                source: .set(set),
                onProfileTap: { pk in
                    path.wrappedValue.append(ProfileRoute(pubkey: pk))
                },
                onNoteTap: { eid in
                    path.wrappedValue.append(ThreadRoute(eventId: eid, authorPubkey: nil))
                },
                onHashtagTap: { newTag in
                    path.wrappedValue.append(HashtagFeedRoute(tag: newTag))
                },
                onCardTap: { event in
                    ArticleTapRouting.appendCardTap(to: &path.wrappedValue, event: event)
                }
            )
        } else {
            VStack(spacing: 12) {
                Image(systemName: "questionmark.circle")
                    .font(.system(size: 40))
                    .foregroundStyle(.tertiary)
                Text("Set not found")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Color.wispBackground)
        }
    }
}

// MARK: - Bottom Tab Definition

enum BottomTab: String, CaseIterable {
    // Bottom-bar tabs (unified feed §5): Android's bar with Search in the
    // wallet's slot — Feed · Recipes · Search · Messages · Notifications.
    // Bar ORDER and LAUNCH TAB are separate settings: the launch tab follows
    // the Open-on Interface setting, which defaults to Feed.
    /// The one feed surface (unified feed PR 2): OnlyFood or the general
    /// feed by `FeedViewModel.currentKind`.
    case feed
    case recipes
    case search
    case messages
    case notifications

    // Drawer-only destinations — NOT rendered in the bottom bar. `wallet`
    // stays out of the bar for App Store review; `kitchen` (My Kitchen)
    // moved to the drawer in PR 6 when Messages took its slot. Their paths
    // and thread chains are unchanged; only membership moved.
    case kitchen
    case wallet

    /// The five cases rendered in the bottom bar, in display order.
    /// Drawer-only destinations are intentionally excluded.
    static let bottomBarCases: [BottomTab] = [.feed, .recipes, .search, .messages, .notifications]

    /// Android's read-only bar drops Messages (and Wallet); watch-only
    /// accounts cannot send DMs, and the drawer already gated the row.
    static func bottomBarCases(watchOnly: Bool) -> [BottomTab] {
        watchOnly ? bottomBarCases.filter { $0 != .messages } : bottomBarCases
    }

    /// Destinations reachable only from the drawer.
    static let drawerOnlyCases: [BottomTab] = allCases.filter { !bottomBarCases.contains($0) }

    /// Unread dot on dark grounds — brand amber-400 (`#FBBF24`), lighter
    /// than the tinted nav icons so it reads as an alert rather than
    /// blending in (Android `UnreadDotColor`).
    static let unreadDotColorDark = Color(red: 0xFB / 255, green: 0xBF / 255, blue: 0x24 / 255)

    /// Unread dot on light grounds — amber-700 (`#B45309`). Amber-400 is a
    /// near-white-on-white 1.2:1 against the light backgrounds the presets
    /// ship (the brand light ground is #D8D8D8) and the dot all but
    /// vanished; the deeper amber holds the same hue while clearing the
    /// 3:1 WCAG non-text floor on every light palette.
    static let unreadDotColorLight = Color(red: 0xB4 / 255, green: 0x53 / 255, blue: 0x09 / 255)

    /// The unread dot for the ground it is drawn on.
    static func unreadDotColor(isDark: Bool) -> Color {
        isDark ? unreadDotColorDark : unreadDotColorLight
    }

    /// Bar glyph point size: 24pt, Feed 26pt (Android 21dp with the flame
    /// bumped to 24dp — the flame reads small next to its siblings).
    var barGlyphSize: CGFloat { self == .feed ? 26 : 24 }

    var icon: String {
        switch self {
        case .feed: "ZapNavFlame"
        case .recipes: "ZapNavRecipes"
        case .search: "magnifyingglass"
        case .messages: "ZapNavChat"
        case .notifications: "ZapNavAlert"
        case .kitchen: "fork.knife"
        case .wallet: "creditcard"
        }
    }

    var selectedIcon: String {
        switch self {
        case .feed: "ZapNavFlameFill"
        case .recipes: "ZapNavRecipes"
        case .search: "magnifyingglass"
        case .messages: "ZapNavChatFill"
        case .notifications: "ZapNavAlertFill"
        case .kitchen: "fork.knife"
        case .wallet: "creditcard.fill"
        }
    }

    /// Tabs carrying Android's custom nav vectors (flame, utensils, chat,
    /// alert) as catalog assets. Search stays on the SF Symbol magnifier —
    /// Android has no search nav vector and the web client uses a magnifier
    /// too — and the drawer-only rows keep their symbols.
    var usesCustomGlyph: Bool {
        switch self {
        case .feed, .recipes, .messages, .notifications: true
        case .search, .kitchen, .wallet: false
        }
    }

    /// The bar glyph, template-rendered so `foregroundStyle` tints it. Custom
    /// vectors resize by frame (SF Symbols by font) — both sized to
    /// `barGlyphSize` so siblings align on the shared 30pt row.
    ///
    /// `zapping` is the Notifications tab's zap-burst state: Android swaps
    /// that tab's glyph to `ic_bolt` while the burst runs, so the bell gives
    /// way to a bolt here for the same window.
    @ViewBuilder
    func glyph(selected: Bool, zapping: Bool = false) -> some View {
        if zapping {
            Image(systemName: AppSettings.zapSymbol)
                .font(.system(size: barGlyphSize))
        } else {
            unburstGlyph(selected: selected)
        }
    }

    @ViewBuilder
    private func unburstGlyph(selected: Bool) -> some View {
        let name = selected ? selectedIcon : icon
        if usesCustomGlyph {
            Image(name)
                .resizable()
                .aspectRatio(contentMode: .fit)
                .frame(height: barGlyphSize)
        } else {
            Image(systemName: name)
                .font(.system(size: barGlyphSize))
        }
    }

    /// Human-readable label for placeholder surfaces and accessibility.
    var title: String {
        switch self {
        case .recipes: "Recipes"
        case .feed: "Feed"
        case .search: "Search"
        case .kitchen: "My Kitchen"
        case .notifications: "Notifications"
        case .wallet: "Wallet"
        case .messages: "Messages"
        }
    }
}
