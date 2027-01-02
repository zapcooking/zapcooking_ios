import SwiftUI
import UIKit

@main
struct wispApp: App {
    @UIApplicationDelegateAdaptor private var delegate: WispAppDelegate
    @State private var settings = AppSettings.shared
    @State private var powPrefs = PowPreferences.shared
    @State private var audioPlayer = AudioPlayerStore.shared

    init() {
        #if DEBUG
        // Diagnostics for the once-per-session feed freeze: logs any >250ms
        // main-thread stall + the breadcrumb/note that triggered it. See
        // MainThreadWatchdog.swift. No-op in release.
        MainThreadWatchdog.shared.start()
        #endif
        NsecPasteGuard.setUp()
        try? ObjectBoxSetup.setUp()
        if !Self.staysOffline { Self.startOnlineWork() }

        // Drop UIKit's 1pt hairline shadow under every UINavigationBar so views
        // that paint a custom toolbar background (e.g. ProfileView with a pinned
        // tab strip directly under the nav bar) read as one continuous header.
        // SwiftUI's `.toolbarBackground` doesn't expose shadow control.
        let appearance = UINavigationBarAppearance()
        appearance.configureWithDefaultBackground()
        appearance.shadowColor = .clear
        UINavigationBar.appearance().standardAppearance = appearance
        UINavigationBar.appearance().scrollEdgeAppearance = appearance
        UINavigationBar.appearance().compactAppearance = appearance
    }

    /// The chat room test screens stand in for every relay, so startup must not go online under them either.
    private static var staysOffline: Bool {
        #if DEBUG
        !Set(ProcessInfo.processInfo.arguments).isDisjoint(with: ["-RoomChangesHarness", "-LeaveGroupHarness"])
        #else
        false
        #endif
    }

    private static func startOnlineWork() {
        // Estimate device-clock skew so outgoing event `created_at` is correct even
        // when the wall clock is off (relays reject future timestamps). Re-syncs on
        // foreground entry, throttled inside NostrClock.
        NostrClock.bootstrap()
        // Cook+ region gate (US storefront only, fails closed). Skipped in
        // the unit-test host so hosted tests stay not-US and never reach
        // StoreKit; tests inject the storefront instead.
        if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] == nil {
            CookPlusRegion.shared.start()
        }
        Task {
            await ExchangeRateService.shared.refresh()
            await ExchangeRateCache.shared.updateFromService()
        }
        // Aggressively warm avatar cache for every profile we've ever persisted
        // so feed/profile/notifications surfaces render their avatars without a
        // network round-trip after the first launch.
        Task.detached(priority: .utility) {
            await AvatarPrefetcher.shared.sweepPersistedProfiles()
        }
    }

    #if DEBUG
    /// Relay-driven verification hook: seed a watch-only login so harness
    /// screens (`-ThreadHarnessSeed` and friends) can run against real
    /// relay data without driving the sign-up UI. No-op once any account
    /// exists — a real login is never overwritten.
    private static func seedWatchOnlyLoginIfRequested() {
        guard let pk = launchValue(of: "-WatchOnlyLogin"), NostrKey.load() == nil else { return }
        _ = try? NostrKey.saveWatchOnly(pubkey: pk, acceptance: .now())
        UserDefaults.standard.set(true, forKey: "onboarding_done_\(pk)")
    }

    /// Value following a launch flag, e.g. `-WatchOnlyLogin <pubkey>`.
    private static func launchValue(of flag: String) -> String? {
        let args = ProcessInfo.processInfo.arguments
        guard let index = args.firstIndex(of: flag), index + 1 < args.count else { return nil }
        return args[index + 1]
    }
    #endif

    var body: some Scene {
        WindowGroup {
            #if DEBUG
            if ProcessInfo.processInfo.arguments.contains("-ComposerDragHarness") {
                ComposerDragHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-ScheduledListHarness") {
                ScheduledListHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-ZapGatingHarness") {
                ZapGatingHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-EmojiLibraryHarness") {
                EmojiLibraryHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-EmojiReactionHarness") {
                EmojiReactionHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-WalletAddressHarness") {
                WalletAddressHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-WalletPhraseHarness") {
                WalletPhraseHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-RecipeGridHarness") {
                RecipeGridHarness()
            } else if let scenario = Self.launchValue(of: "-RecipeFeedSpreadHarness")
                .flatMap(RecipeFeedSpreadHarness.Scenario.init(rawValue:)) {
                RecipeFeedSpreadHarness(scenario: scenario)
            } else if ProcessInfo.processInfo.arguments.contains("-NotificationRowHarness") {
                NotificationRowHarness()
                    .environment(settings)
                    .environment(powPrefs)
                    .environment(audioPlayer)
            } else if let flag = ProcessInfo.processInfo.arguments.firstIndex(of: "-NotificationRowTargetHarness"),
                      ProcessInfo.processInfo.arguments.indices.contains(flag + 1),
                      let scenario = NotificationRowTargetHarness.Scenario(
                          rawValue: ProcessInfo.processInfo.arguments[flag + 1]) {
                NotificationRowTargetHarness(scenario: scenario)
                    .environment(settings)
                    .environment(powPrefs)
                    .environment(audioPlayer)
                    .preferredColorScheme(settings.preferredColorScheme)
            } else if let flag = ProcessInfo.processInfo.arguments.firstIndex(of: "-ProfileRecipesHarness"),
                      ProcessInfo.processInfo.arguments.indices.contains(flag + 1),
                      let scenario = ProfileRecipesHarness.Scenario(
                          rawValue: ProcessInfo.processInfo.arguments[flag + 1]) {
                ProfileRecipesHarness(scenario: scenario)
                    .environment(settings)
                    .environment(powPrefs)
                    .environment(audioPlayer)
                    .preferredColorScheme(settings.preferredColorScheme)
            } else if let flag = ProcessInfo.processInfo.arguments.firstIndex(of: "-RecipePacksHarness"),
                      ProcessInfo.processInfo.arguments.indices.contains(flag + 1),
                      let scenario = RecipePacksHarness.Scenario(
                          rawValue: ProcessInfo.processInfo.arguments[flag + 1]) {
                RecipePacksHarness(scenario: scenario)
            } else if let flag = ProcessInfo.processInfo.arguments.firstIndex(of: "-PlannerHarness"),
                      ProcessInfo.processInfo.arguments.indices.contains(flag + 1),
                      let scenario = PlannerHarness.Scenario(
                          rawValue: ProcessInfo.processInfo.arguments[flag + 1]) {
                PlannerHarness(
                    scenario: scenario,
                    cheffy: Self.launchValue(of: "-CheffyHarness").flatMap(PlannerHarness.CheffyAnswer.init(rawValue:))
                )
            } else if let flag = ProcessInfo.processInfo.arguments.firstIndex(of: "-InvoiceCardHarness"),
                      ProcessInfo.processInfo.arguments.indices.contains(flag + 1),
                      let scenario = InvoiceCardHarness.Scenario(rawValue: ProcessInfo.processInfo.arguments[flag + 1]) {
                InvoiceCardHarness(scenario: scenario)
                    .environment(settings)
                    .environment(powPrefs)
                    .environment(audioPlayer)
                    .preferredColorScheme(settings.preferredColorScheme)
            } else if let scenario = Self.launchValue(of: "-NourishScoringHarness")
                .flatMap(NourishScoringHarness.Scenario.init(rawValue:)) {
                NourishScoringHarness(scenario: scenario)
            } else if let scenario = Self.launchValue(of: "-InboxNoticeHarness")
                .flatMap(InboxNoticeHarness.Scenario.init(rawValue:)) {
                InboxNoticeHarness(scenario: scenario)
            } else if let scenario = Self.launchValue(of: "-LogoutQuestionHarness")
                .flatMap(LogoutQuestionHarness.Scenario.init(rawValue:)) {
                LogoutQuestionHarness(scenario: scenario)
            } else if ProcessInfo.processInfo.arguments.contains("-ListRefusalHarness") {
                ListRefusalHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-LeaveGroupHarness") {
                LeaveGroupHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-RoomChangesHarness") {
                RoomChangesHarness()
            } else if ProcessInfo.processInfo.arguments.contains("-VideoCardHarness") {
                VideoCardHarness()
                    .environment(settings)
                    .environment(powPrefs)
                    .environment(audioPlayer)
            } else if ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil {
                // Hosting the unit tests: the real screen would load pictures and
                // hold up the main thread under them. Not set in UI tests, where
                // the app is a separate process.
                Color.clear
            } else {
                rootContent
            }
            #else
            rootContent
            #endif
        }
    }

    /// The real app. Split out so the DEBUG harness switch above stays a
    /// two-line branch instead of wrapping the whole modifier chain.
    @ViewBuilder
    private var rootContent: some View {
        #if DEBUG
        let _ = Self.seedWatchOnlyLoginIfRequested()
        #endif
        RootContainer()
            .environment(settings)
            .environment(powPrefs)
            .environment(audioPlayer)
            .preferredColorScheme(settings.preferredColorScheme)
            // Keep the home indicator drawn over our own bottom bar
            // instead of leaving it to `.automatic`, which lets the
            // system dim or drop it. The window's interface style and
            // the palette are resolved from the same Appearance
            // preference, so the indicator's auto-chosen tint always
            // contrasts with the ground the bar is painted on.
            .persistentSystemOverlays(.visible)
            .onOpenURL { url in
                if url.scheme == "wisp", url.host == "share" {
                    let files = PendingShareStore.consumePendingFiles()
                    guard !files.isEmpty else { return }
                    // A text/link share stages one `.sharetext` file
                    // instead of media — see `ShareViewController`.
                    if let textFile = files.first(where: { $0.pathExtension == PendingShareStore.textFileExtension }),
                       let text = try? String(contentsOf: textFile, encoding: .utf8),
                       !text.isEmpty {
                        NotificationCenter.default.post(name: .pendingShareReceived, object: PendingShareItem(text: text))
                        return
                    }
                    let providers = files.compactMap { NSItemProvider(contentsOf: $0) }
                    guard !providers.isEmpty else { return }
                    NotificationCenter.default.post(name: .pendingShareReceived, object: PendingShareItem(providers: providers))
                    return
                }
            }
    }
}

private struct RootContainer: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let resolved = settings.resolveTheme(systemColorScheme: systemColorScheme, contrast: contrast)
        ResolvedThemeProxy.update(resolved)
        return ContentView()
            .environment(\.theme, resolved)
            .id("\(settings.colorScheme.rawValue)-\(systemColorScheme == .dark)-\(contrast == .increased)")
    }
}
