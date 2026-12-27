import SwiftUI

struct SidebarDrawerView: View {
    let profile: ProfileData?
    let keypair: Keypair
    let onClose: () -> Void
    /// Whether the drawer is currently presented. The mini-wallet widget keys
    /// its balance refresh off this. Note MainView's startup already prewarms
    /// a configured wallet (95ff262, near-instant wallet load), so this is a
    /// freshness pass and a retry path — not the wallet's first startup.
    var isVisible: Bool = false
    private var pubkey: String { keypair.pubkey }
    let onSelectTab: (BottomTab) -> Void
    let onLogout: () -> Void
    var onSwitchAccount: (Keypair) -> Void = { _ in }
    var onAddAccount: () -> Void = {}
    var onOpenProfile: () -> Void = {}
    /// Route to another user's profile by hex pubkey — used when the QR sheet
    /// scans someone else's Nostr QR.
    var onOpenProfileByPubkey: (String) -> Void = { _ in }
    var onOpenInterface: () -> Void = {}
    var onOpenKeys: () -> Void = {}
    var onOpenDraftsScheduled: () -> Void = {}
    /// Gadgets sheet — timers (1.8a). Converter is a follow-up.
    var onOpenGadgets: () -> Void = {}
    var onOpenCustomEmojis: () -> Void = {}
    var onOpenLists: () -> Void = {}
    var onOpenPolls: () -> Void = {}
    var onOpenBites: () -> Void = {}
    /// Memories ("On this day") sheet — the user's own notes 1/2/3 years back.
    var onOpenMemories: () -> Void = {}
    var onOpenHashtagSets: () -> Void = {}
    var onOpenSocialGraph: () -> Void = {}
    var onOpenSafety: () -> Void = {}
    var onOpenProofOfWork: () -> Void = {}
    var onOpenRelays: () -> Void = {}
    var onOpenMediaServers: () -> Void = {}
    /// Feed Relay row (feed/onlyfood-polish): the relay-count pill left the
    /// feed top bar, so the drawer carries the connected count and opens
    /// `RelayPickerSheet`. Count and closure only — the drawer does not take
    /// the feed view model.
    /// `nil` hides the value (OnlyFood — see `DrawerRelayRow.count`).
    var connectedRelayCount: Int? = nil
    var onOpenRelayPicker: () -> Void = {}
    /// Settings → About: policy links (privacy, terms, child safety) — the
    /// in-app placement Android uses (drawer → About → Policies).
    var onOpenAbout: () -> Void = {}
    /// Settings → Data Recovery (Lazarus): restore a list another client
    /// overwrote, from relay history.
    var onOpenDataRecovery: () -> Void = {}
    /// Settings → Account: Delete Account (Guideline 5.1.1(v) asks that it
    /// be easy to find, so it is the first Settings row).
    var onOpenAccount: () -> Void = {}
    /// Meal plan changes that logging out would delete.
    var unsavedMeals: (Keypair) -> UnsavedLogout.Source = { .live($0) }

    @Environment(AppSettings.self) private var settings
    @Environment(WalletStore.self) private var walletStore
    @Environment(\.theme) private var theme

    @State private var settingsExpanded = false
    @State private var showAccountSwitcher = false
    @State private var showLogoutConfirm = false
    @State private var unsavedLogout: UnsavedLogout?
    @State private var logsOutWhenClosed = false
    @State private var hasSavedMessages = true
    @State private var hasWalletPhrase = true
    /// One that isn't live yet.
    @State private var hasBite = false
    @State private var showQRSheet = false
    @State private var showStatusEditor = false
    @State private var statusDraft = ""
    @State private var userStatus: String? = nil
    @State private var torEnabled = false
    @State private var crashTapCount = 0
    @State private var crashTapResetTask: Task<Void, Never>?

    private var logoutAccount: LogoutQuestion.Account {
        if keypair.isRemote { return .signerApp }
        if keypair.isWatchOnly { return .watchOnly }
        return .key
    }
    private var logoutText: String {
        let text = LogoutQuestion.text(for: logoutAccount, hasWalletPhrase: hasWalletPhrase, hasSavedMessages: hasSavedMessages)
        return hasBite ? "\(BitesText.logout)\n\n\(text)" : text
    }
    private var displayName: String { profile?.displayString ?? truncatedPubkey }
    private var truncatedPubkey: String {
        Nip19.shortNpub(hex: pubkey)
    }
    private var npub: String {
        if let data = Hex.decode(pubkey), let s = Nip19.npubEncode(pubkey: Array(data)) {
            return s
        }
        return pubkey
    }
    private var subtitleText: String {
        if let nip05 = profile?.nip05, !nip05.isEmpty { return nip05.nip05DisplayString }
        return String(npub.prefix(16)) + "\u{2026}"
    }
    private var versionString: String {
        let v = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "0.0"
        return "Zap Cooking v\(v)"
    }
    private var accounts: [String] {
        var list = NostrKey.accounts()
        if !list.contains(pubkey) { list.insert(pubkey, at: 0) }
        return list
    }

    private static func cachedStatusKey(_ pubkey: String) -> String {
        "user_status_general_\(pubkey)"
    }

    /// Restore the last-seen status from UserDefaults so the drawer never
    /// flashes the empty placeholder when a relay query is in flight or
    /// fails. Refreshed in the background by `loadStatus()`.
    private func loadCachedStatus() {
        let cached = UserDefaults.standard.string(forKey: Self.cachedStatusKey(pubkey))
        if let cached, !cached.isEmpty { userStatus = cached }
    }

    private func loadStatus() async {
        var relays = await RelayListRepository.shared.getWriteRelays(pubkey)
        if relays.isEmpty { relays = await RelayListRepository.shared.getReadRelays(pubkey) }
        if relays.isEmpty { return }
        let filter = NostrFilter(
            kinds: [Nip38.kindUserStatus],
            authors: [pubkey],
            dTags: [Nip38.dTagGeneral],
            limit: 1
        )
        let events = await RelayPool.query(relays: relays, filter: filter, timeout: 6)
        guard let latest = events.max(by: { $0.createdAt < $1.createdAt }) else { return }
        let trimmed = latest.content.trimmingCharacters(in: .whitespacesAndNewlines)
        userStatus = trimmed.isEmpty ? nil : trimmed
    }

    private func publishStatus(_ content: String) async {
        guard let event = try? await Signer.sign(
            keypair: keypair,
            kind: Nip38.kindUserStatus,
            tags: Nip38.buildStatusTags(),
            content: content
        ) else { return }
        var relays = await RelayListRepository.shared.getWriteRelays(pubkey)
        if relays.isEmpty { relays = ["wss://relay.primal.net"] }
        _ = await RelayPool.publish(event: event, to: relays, timeout: 6)
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.wispBackground.ignoresSafeArea()

            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(spacing: 0) {
                        headerSection
                            .padding(.top, 16)
                            .padding(.horizontal, 16)
                            .padding(.bottom, 12)

                        if !keypair.isWatchOnly {
                            SidebarMiniWalletView(keypair: keypair) {
                                onSelectTab(.wallet)
                            }
                        }

                        DrawerRow(icon: "person", label: "My Profile") {
                            onOpenProfile()
                        }

                        primaryItems

                        if settingsExpanded {
                            settingsItems
                                .transition(.opacity)
                        }

                        Spacer(minLength: 16)

                        Divider().overlay(Color.wispSurfaceVariant.opacity(0.5))
                            .padding(.vertical, 8)

                        logoutButton

                        versionFooter
                            .padding(.top, 16)
                            .padding(.bottom, 24)
                    }
                }
                .onChange(of: settingsExpanded) { _, expanded in
                    if expanded {
                        Task { @MainActor in
                            try? await Task.sleep(for: .milliseconds(300))
                            withAnimation {
                                proxy.scrollTo("settingsBottom", anchor: .bottom)
                            }
                        }
                    }
                }
            }
        }
        .alert("Logout", isPresented: $showLogoutConfirm) {
            Button("Cancel", role: .cancel) {}
            Button("Logout", role: .destructive) { onLogout() }
        } message: {
            Text(logoutText)
        }
        .sheet(item: $unsavedLogout, onDismiss: {
            guard logsOutWhenClosed else { return }
            logsOutWhenClosed = false
            onLogout()
        }) { question in
            UnsavedLogoutSheet(question: question, reminders: logoutText, onStay: { unsavedLogout = nil })
                // However it's closed: staying, unless the cook chose to leave.
                .onDisappear { question.stay() }
        }
        // It was about the account that was active.
        .onChange(of: pubkey) { unsavedLogout = nil }
        .alert("Update Status", isPresented: $showStatusEditor) {
            TextField("What are you up to?", text: $statusDraft)
            Button("Cancel", role: .cancel) {}
            Button("Update") {
                let trimmed = statusDraft.trimmingCharacters(in: .whitespacesAndNewlines)
                let newStatus = trimmed.isEmpty ? nil : trimmed
                userStatus = newStatus
                Task { await publishStatus(newStatus ?? "") }
            }
        }
        .task(id: pubkey) {
            await loadStatus()
        }
        .task(id: isVisible) {
            // Refresh the configured wallet's balance when the drawer opens
            // so the stripe's figure is live, and retry the startup if
            // MainView's launch-time prewarm failed (e.g. no network at
            // launch). `startIfConfigured` is idempotent — an
            // already-connected wallet just gets a balance/transaction
            // refresh.
            guard isVisible, !keypair.isWatchOnly else { return }
            await walletStore.startIfConfigured()
        }
        .sheet(isPresented: $showQRSheet) {
            ProfileQrSheet(
                pubkey: pubkey,
                displayName: displayName,
                avatarUrl: profile?.picture,
                lud16: profile?.lud16,
                onOpenProfile: onOpenProfileByPubkey
            )
        }
        .sheet(isPresented: $showAccountSwitcher) {
            AccountSwitcherSheet(
                initialAccounts: accounts,
                activePubkey: pubkey,
                activeProfile: profile,
                onSwitchAccount: onSwitchAccount,
                onAddAccount: onAddAccount
            )
        }
    }

    // MARK: - Header

    /// Dark mode sinks the pill below the drawer surface — Tailwind gray-950
    /// (`#030712`), a step darker than the palette's gray-900 background — so
    /// the avatar reads as a punch-out. Light keeps the palette surface.
    private var accountPillBackground: Color {
        theme.isDark ? Color.hex(0xFF030712) : theme.palette.surfaceVariant
    }

    private var headerSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center) {
                // Avatar + account count in one capsule: the whole pill is a
                // single tap target that opens the account switcher (switch
                // or add an account), with a "+N" badge counting the other
                // accounts when more than one is signed in. The avatar runs
                // the full height of the capsule and sits flush with the
                // leading edge — its circle IS the capsule's left cap.
                let otherCount = accounts.count - 1
                Button {
                    showAccountSwitcher = true
                } label: {
                    HStack(spacing: 8) {
                        CachedAvatarView(url: profile?.picture, size: 56, alwaysLoad: true)
                        Image(systemName: "person.2")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(Color.secondary)
                        if otherCount > 0 {
                            Text("+\(otherCount)")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundStyle(Color.secondary)
                        }
                    }
                    .padding(.trailing, 14)
                    .background(accountPillBackground, in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Switch account")
                .accessibilityIdentifier("drawer-account-switcher")

                Spacer()
                HStack(spacing: 4) {
                    Button {
                        torEnabled.toggle()
                    } label: {
                        Image(systemName: "shield.lefthalf.filled")
                            .font(.system(size: 20))
                            .foregroundStyle(torEnabled ? Color.wispPrimary : .secondary.opacity(0.5))
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)

                    Button {
                        @Bindable var s = settings
                        s.colorScheme = (settings.colorScheme == .dark) ? .light : .dark
                    } label: {
                        Image(systemName: settings.colorScheme == .dark ? "moon.fill" : "sun.max.fill")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)

                    Button {
                        showQRSheet = true
                    } label: {
                        Image(systemName: "qrcode")
                            .font(.system(size: 20))
                            .foregroundStyle(.secondary)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    EmojiText(
                        displayName,
                        emojiMap: profile?.emojiMap ?? [:],
                        textStyle: .body,
                        weight: .semibold,
                        color: .label,
                        lineLimit: 1
                    )

                }

                Text(subtitleText)
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            if !keypair.isWatchOnly {
                Button {
                    statusDraft = userStatus ?? ""
                    showStatusEditor = true
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "pencil")
                            .font(.system(size: userStatus == nil ? 14 : 12))
                            .foregroundStyle(.secondary)
                        Text(userStatus ?? "Set status\u{2026}")
                            .font(.system(size: 12).italic())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
                .buttonStyle(.plain)
            }
        }
    }

    // MARK: - Primary items

    private var primaryItems: some View {
        VStack(spacing: 0) {
            DrawerRow(icon: "magnifyingglass", label: "Search") {
                onSelectTab(.search)
            }
            // My Kitchen left the bottom bar in unified feed PR 6 (Messages
            // took its slot); the wallet lives in the mini-wallet stripe near
            // the top of the drawer — still drawer-only for App Store review.
            DrawerRow(icon: "fork.knife", label: "My Kitchen") {
                onSelectTab(.kitchen)
            }
            if FeatureFlags.bitesEnabled {
                DrawerRow(icon: "play.rectangle.on.rectangle", label: BitesText.name) {
                    onOpenBites()
                }
            }
            DrawerRow(
                icon: "network",
                label: "Feed Relay",
                trailingValue: connectedRelayCount.map { DrawerRelayRow.value(count: $0) },
                trailingTint: DrawerRelayRow.tint(count: connectedRelayCount ?? 0)
            ) {
                onOpenRelayPicker()
            }
            .accessibilityIdentifier("drawer-feed-relay")
            DrawerRow(icon: "list.bullet", label: "Lists") {
                onOpenLists()
            }
            DrawerRow(icon: "chart.bar", label: "My Polls") {
                onOpenPolls()
            }
            DrawerRow(icon: "calendar", label: "Memories") {
                onOpenMemories()
            }
            .accessibilityIdentifier("drawer-memories")
            DrawerRow(icon: "number.square", label: "Hashtag Sets") {
                onOpenHashtagSets()
            }
            DrawerRow(icon: "pencil", label: "Drafts & Scheduled") {
                onOpenDraftsScheduled()
            }
            DrawerRow(icon: "timer", assetIcon: "ZapNavGadgets", label: "Gadgets") {
                onOpenGadgets()
            }
            DrawerRow(
                icon: "gearshape",
                label: "Settings",
                trailingChevron: settingsExpanded ? .expanded : .collapsed
            ) {
                withAnimation(.easeInOut(duration: 0.2)) {
                    settingsExpanded.toggle()
                }
            }
        }
    }

    // MARK: - Settings items

    private var settingsItems: some View {
        VStack(spacing: 0) {
            DrawerRow(icon: "person.crop.circle", label: "Account", indented: true) { onOpenAccount() }
                .accessibilityIdentifier("drawer-account")
            DrawerRow(icon: "paintpalette", label: "Interface", indented: true) {
                onOpenInterface()
            }
            DrawerRow(icon: "server.rack", label: "Relays", indented: true) { onOpenRelays() }
            DrawerRow(icon: "cloud", label: "Media Servers", indented: true) { onOpenMediaServers() }
            DrawerRow(icon: "key", label: "Keys", indented: true) { onOpenKeys() }
            DrawerRow(icon: "hand.raised", label: "Safety", indented: true) { onOpenSafety() }
            DrawerRow(icon: "shield", label: "Proof of Work", indented: true) { onOpenProofOfWork() }
            DrawerRow(icon: "point.3.connected.trianglepath.dotted", label: "Social Graph", indented: true) { onOpenSocialGraph() }
            DrawerRow(icon: "face.smiling", label: "Custom Emojis", indented: true) {
                onOpenCustomEmojis()
            }
            DrawerRow(icon: "clock.arrow.circlepath", label: "Data Recovery", indented: true) {
                onOpenDataRecovery()
            }
            .accessibilityIdentifier("drawer-data-recovery")
            DrawerRow(icon: "info.circle", label: "About", indented: true) { onOpenAbout() }
            // DrawerRow(icon: "heart", label: "Relay Health", indented: true) { onClose() }
            // DrawerRow(icon: "ladybug", label: "Console", indented: true) { onClose() }
            Color.clear.frame(height: 1).id("settingsBottom")
        }
    }

    // MARK: - Logout & version

    private var logoutButton: some View {
        DrawerRow(
            icon: "rectangle.portrait.and.arrow.right",
            label: "Logout",
            tint: .red
        ) {
            Task {
                hasWalletPhrase = LogoutQuestion.hasWalletPhrase(pubkey)
                hasBite = BiteShots.isWaiting(in: BiteShots.folder(for: pubkey))
                hasSavedMessages = await LogoutQuestion.hasSavedMessages(pubkey)
                unsavedLogout = UnsavedLogout(unsavedMeals(keypair)) {
                    logsOutWhenClosed = true
                    unsavedLogout = nil
                }
                if unsavedLogout == nil { showLogoutConfirm = true }
            }
        }
    }

    private var versionFooter: some View {
        // Crash-reporting QA hook: 7 taps within 2 s of each other crash the
        // app on purpose ("Test crash"). The version label is the
        // conventional multi-tap spot and has no competing action — the
        // hook's previous home was the drawer avatar, which now opens the
        // account switcher.
        Button {
            handleCrashTestTap()
        } label: {
            HStack(spacing: 6) {
                Image("ZcLogo")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 16, height: 16)
                    .opacity(0.3)
                Text(versionString)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary.opacity(0.5))
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.plain)
    }

    private func handleCrashTestTap() {
        crashTapCount += 1
        if crashTapCount >= 7 {
            fatalError("Test crash")
        }
        crashTapResetTask?.cancel()
        crashTapResetTask = Task {
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            if !Task.isCancelled {
                crashTapCount = 0
            }
        }
    }

}

// MARK: - Mini wallet widget

/// Compact live-balance stripe replacing the Wallet row in the drawer menu.
/// Shows the active wallet's balance (compacted to "1.2M"-style once the
/// grouped number gets long), a hide/show toggle that shares the wallet
/// dashboard's per-pubkey display-mode state, and a "Set up wallet" call to
/// action when no wallet is configured. Tapping the stripe opens the wallet
/// tab.
private struct SidebarMiniWalletView: View {
    let keypair: Keypair
    let onSelectWallet: () -> Void

    @Environment(WalletStore.self) private var store
    /// Same key the wallet dashboard's balance display uses, so hiding here
    /// hides there and vice versa.
    @AppStorage private var balanceDisplayRaw: String
    /// Display mode saved when hiding, restored on un-hide so a fiat-mode
    /// dashboard isn't reset to sats by the drawer's toggle — same key and
    /// behavior as the Android stripe (zap_cooking_android#267) and
    /// upstream wisp-ios#474.
    @AppStorage private var unhideDisplayRaw: String
    @AppStorage("walletBalanceUnit") private var balanceUnitRaw: String = WalletBalanceUnit.sats.rawValue

    private static let unhideKeyPrefix = "walletBalanceDisplayRestore_"

    init(keypair: Keypair, onSelectWallet: @escaping () -> Void) {
        self.keypair = keypair
        self.onSelectWallet = onSelectWallet
        _balanceDisplayRaw = AppStorage(
            wrappedValue: WalletBalanceDisplayMode.sats.rawValue,
            WalletBalanceDisplayMode.storageKey(pubkey: keypair.pubkey)
        )
        _unhideDisplayRaw = AppStorage(
            wrappedValue: WalletBalanceDisplayMode.sats.rawValue,
            Self.unhideKeyPrefix + keypair.pubkey
        )
    }

    private var displayMode: WalletBalanceDisplayMode {
        WalletBalanceDisplayMode(rawValue: balanceDisplayRaw) ?? .sats
    }

    private var balanceUnit: WalletBalanceUnit {
        WalletBalanceUnit(rawValue: balanceUnitRaw) ?? .sats
    }

    var body: some View {
        // The stripe is a real Button, not an onTapGesture, so VoiceOver
        // exposes it — especially the "Set up wallet" state — as activatable.
        // The eye toggle is a sibling, not nested inside the button: a nested
        // control gets swallowed into the parent button's accessibility
        // element and stops being individually focusable.
        HStack(spacing: 16) {
            Button(action: onSelectWallet) {
                HStack(spacing: 16) {
                    Image(systemName: "creditcard")
                        .font(.system(size: 20))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)

                    content

                    Spacer(minLength: 8)

                    if store.mode == nil {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                }
                // Same leading padding as `DrawerRow` so the icon and label
                // line up with the rest of the menu; the vertical padding
                // lives inside the button so its tap target is the full
                // stripe height. The edge-to-edge background stripe is what
                // sets the widget apart.
                .padding(.leading, 12)
                .padding(.vertical, 12)
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if store.mode != nil {
                hideToggleButton
            }
        }
        .padding(.trailing, 16)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.wispSurfaceVariant.opacity(0.5))
    }

    @ViewBuilder private var content: some View {
        if store.mode == nil {
            // No wallet configured — the whole stripe acts as the setup button.
            Text("Set up wallet")
                .font(.body.weight(.semibold))
                .foregroundStyle(Color.primary)
        } else if usdPrimary, displayMode != .hidden,
                  let stable = store.stableBalance,
                  let compact = stable.amountCompact {
            // USD mode leads here too — same hierarchy as the dashboard, so
            // the stripe can't read "$18.61" as what the 631 sats are worth.
            VStack(alignment: .leading, spacing: 2) {
                Text("$\(compact) \(stable.ticker)")
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .contentTransition(.numericText())
                if let msats = store.balanceMsats {
                    Text("\(numberString(msats / 1000)) sats available")
                        .font(.system(size: 12, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 2) {
                balanceLine
                    .font(.system(size: 17, weight: .semibold, design: .rounded))
                    .foregroundStyle(Color.primary)
                    .lineLimit(1)
                    .contentTransition(.numericText())
                    .animation(.easeInOut(duration: 0.25), value: store.balanceMsats)
                // USDB held with USD mode off rides under the sats, worded so
                // it can't read as a valuation of them. Hidden with the
                // balance itself.
                if displayMode != .hidden, !usdPrimary,
                   let stable = store.stableBalance,
                   let compact = stable.amountCompact,
                   stable.hasBalance {
                    Text("$\(compact) in \(stable.ticker)")
                        .font(.system(size: 12, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .animation(.easeInOut(duration: 0.25), value: compact)
                }
            }
        }
    }

    /// USD mode active with a USDB balance: the token is the main balance —
    /// mirrors the dashboard's hierarchy.
    private var usdPrimary: Bool {
        store.stableBalance?.active == true && store.stableBalance?.hasBalance == true
    }

    /// One `Text` so VoiceOver reads the figure as a unit. Compacts long
    /// balances ("1,234,567 sats" → "1.2M sats") to keep the stripe on one
    /// line; fiat display mode renders the converted amount when a rate is
    /// cached, falling back to the unit display like the dashboard does.
    private var balanceLine: Text {
        if displayMode == .hidden {
            return Text("* * * * *")
        }
        guard let msats = store.balanceMsats else {
            // Never render an unknown balance as "0" — see `awaitingBalance`
            // in `WalletView.balanceCard`.
            return Text("…")
        }
        let sats = msats / 1000
        if displayMode == .fiat, let fiat = CurrencyFormatter.walletFiat(sats: sats) {
            return Text(fiat)
        }
        if let symbol = balanceUnit.symbolPrefix {
            return Text("\(Image(systemName: symbol)) \(numberString(sats))")
        }
        return Text("\(numberString(sats)) sats")
    }

    private func numberString(_ sats: Int64) -> String {
        sats >= 1_000_000
            ? CurrencyFormatter.formatSatsShort(sats)
            : CurrencyFormatter.formatNumber(sats)
    }

    private var hideToggleButton: some View {
        Button {
            toggleHidden()
        } label: {
            Image(systemName: displayMode == .hidden ? "eye" : "eye.slash")
                .font(.system(size: 15))
                .foregroundStyle(.secondary)
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(displayMode == .hidden ? "Show balance" : "Hide balance")
    }

    /// Hidden ↔ previous mode: hiding saves the current display mode and
    /// un-hiding restores it, so fiat selection made on the dashboard
    /// survives a drawer hide/unhide cycle. Falls back to sats when the
    /// saved value is missing or itself hidden — e.g. hiding was reached
    /// through the dashboard's tap-cycle, which doesn't write the restore
    /// key.
    private func toggleHidden() {
        if displayMode == .hidden {
            balanceDisplayRaw = (unhideDisplayRaw == WalletBalanceDisplayMode.hidden.rawValue)
                ? WalletBalanceDisplayMode.sats.rawValue
                : unhideDisplayRaw
        } else {
            unhideDisplayRaw = balanceDisplayRaw
            balanceDisplayRaw = WalletBalanceDisplayMode.hidden.rawValue
        }
    }
}
