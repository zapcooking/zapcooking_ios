#if DEBUG
import SwiftUI
import UIKit

/// Debug-only host for the real `PlannerView`, reached with
/// `-PlannerHarness <scenario>`. No login and no network: the account is a new key,
/// the relays are made up here, and the recipes and photos are seeded. Encrypting,
/// signing, loading and saving are the real thing.
///
/// `-CheffyHarness <answer>` adds Plan with Cheffy, which is never there without it.
/// The recipes, the membership and Cheffy's answer are made up here too.
struct PlannerHarness: View {
    enum Scenario: String {
        case week, empty, notConfirmed, notConfirmedPlan, locked, readOnly, notSaved, signerRefused
        /// Like `week`, with nothing saved, and the relays that know not answering.
        case savedFailed
        case savedEmpty
        /// Another device changes Friday snack while the cook does.
        case conflict
        /// Nothing can be saved, as in `notSaved`, and unsent changes really are kept on
        /// the phone. `reopened` is the same account later, with relays that work.
        case closed, reopened
        /// `PlannerSection`, going to another account while the recipe picker is open.
        case switching
    }

    enum CheffyAnswer: String {
        /// A meal for everything asked.
        case plan
        /// Two meals fewer, and some recipes that couldn't be loaded.
        case partial
        /// Never answers.
        case slow
        case problem
        case notMember
        /// Like `plan`, for someone who hasn't allowed AI yet.
        case consent
    }

    static let weekId = "2026-W51"
    /// Friday of that week.
    static let today = MealPlanWeek.Day(year: 2026, month: 12, day: 18)

    private let scenario: Scenario
    private let cheffy: CheffyPlanModel.Environment?
    /// Opened from Cheffy's preview.
    @State private var openRecipe: RecipeRoute?
    @State private var store: PlannerStore
    @State private var recipes: RecipeRepository
    @State private var bookmarks: RecipeBookmarkRepository
    @State private var relay: HarnessRelay
    @State private var ready = false
    @State private var session: PlannerSession
    @State private var account: Keypair
    @State private var went = ""
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(scenario: Scenario, cheffy answer: CheffyAnswer? = nil) {
        self.scenario = scenario
        // The same made-up key each time, for the account that comes back.
        let returns = scenario == .closed || scenario == .reopened
        let key = returns ? Data(repeating: 7, count: 32) : Schnorr.randomPrivkey()
        let pubkey = (try? Schnorr.xonlyPubkey(privkey32: key)).map(Hex.encode) ?? ""
        if scenario == .closed { MealPlanUnsent.forget(pubkey) }
        let keypair = Keypair(privkey: Hex.encode(key), pubkey: pubkey)
        cheffy = answer.map { HarnessCheffy.environment($0, pubkey) }
        let relay = HarnessRelay(scenario: scenario)
        _relay = State(initialValue: relay)
        _store = State(initialValue: PlannerStore(keypair: keypair, env: relay.environment, weekId: Self.weekId))
        _account = State(initialValue: keypair)
        _session = State(initialValue: PlannerSession(hooks: .init(
            makeStore: { PlannerStore(keypair: $0, env: relay.environment) },
            isSignedIn: { _ in true }, isWatchOnly: { _ in false }, keepRunning: { {} }
        )))
        let recipes = RecipeRepository(relays: [])
        recipes.ingest(HarnessRecipes.events)
        _recipes = State(initialValue: recipes)
        _bookmarks = State(initialValue: HarnessRecipes.bookmarks(scenario, keypair))
    }

    var body: some View {
        let settings = AppSettings.shared
        let resolved = settings.resolveTheme(systemColorScheme: systemColorScheme, contrast: contrast)
        ResolvedThemeProxy.update(resolved)
        return VStack(spacing: 0) {
            if !went.isEmpty { Text(went).accessibilityIdentifier("harness-went") }
            if ready, scenario == .switching {
                Text(account == store.keypair ? "first account" : "second account")
                PlannerSection(
                    keypair: account, session: session, recipes: recipes, bookmarks: bookmarks,
                    onBrowseRecipes: {}, onCreateRecipe: {}
                )
            } else if ready {
                PlannerView(
                    store: store, recipes: recipes, bookmarks: bookmarks, currentDay: { Self.today },
                    onBrowseRecipes: { went = "browse" }, onCreateRecipe: { went = "create" },
                    isCovered: openRecipe != nil, onOpenRecipe: { openRecipe = $0 },
                    cheffy: cheffy ?? CheffyPlanModel.Environment()
                )
                .overlay {
                    if let openRecipe {
                        VStack {
                            Text(openRecipe.dTag).accessibilityIdentifier("harness-recipe")
                            Button("Back to the planner") { self.openRecipe = nil }
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .background(Color.wispBackground)
                    }
                }
            }
        }
        .background(Color.wispBackground)
        .environment(settings)
        .environment(\.theme, resolved)
        .preferredColorScheme(settings.preferredColorScheme)
        .task {
            await relay.seed(store.keypair)
            ready = true
            guard scenario == .switching else { return }
            // Once the picker has loaded the saved recipes.
            while !bookmarks.hasLoaded { try? await Task.sleep(for: .milliseconds(200)) }
            try? await Task.sleep(for: .seconds(8))
            let key = Schnorr.randomPrivkey()
            guard let pubkey = try? Schnorr.xonlyPubkey(privkey32: key) else { return }
            account = Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(pubkey))
            bookmarks.activate(pubkey: account.pubkey)
        }
    }
}

@MainActor
private enum HarnessCheffy {
    static func environment(_ answer: PlannerHarness.CheffyAnswer, _ pubkey: String) -> CheffyPlanModel.Environment {
        CookPlusRegion.shared.apply(countryCode: CookPlusRegion.usCountryCode)
        let suite = "cheffy-harness"
        let defaults = UserDefaults(suiteName: suite) ?? .standard
        defaults.removePersistentDomain(forName: suite)
        let consent = AiConsentStore(defaults: defaults, version: AiConsent.wording(nourishScoring: false, mealPlan: true).version)
        if answer != .consent { consent.grant(pubkey: pubkey) }
        let isMember = answer != .notMember
        return CheffyPlanModel.Environment(
            isVisible: { _ in true },
            activePubkey: { pubkey },
            consent: consent,
            readMembership: { _ in MembershipStatus(found: isMember, isActive: isMember, owner: true) },
            loadRecipes: { _, _ in
                MealPlanRecipes(
                    candidates: HarnessRecipes.events.compactMap { MealPlanCandidate($0) },
                    failed: answer == .partial ? [.explore] : []
                )
            },
            send: { request, _ in
                switch answer {
                case .slow:
                    try? await Task.sleep(for: .seconds(600))
                    return .problem(.timedOut)
                case .problem: return .problem(.busy)
                case .plan, .partial, .consent, .notMember: return .plan(meals(for: request, skipping: answer == .partial ? 2 : 0))
                }
            },
            hold: { _ in }
        )
    }

    private static func meals(for request: MealPlanGeneration.Request, skipping: Int) -> [MealPlanGeneration.Suggestion] {
        let reasons = ["Quick enough for a weeknight.", "Uses up the fennel.", nil, "Good for leftovers tomorrow."]
        return request.targets.dropLast(skipping).enumerated().compactMap { index, target in
            let fitting = request.candidates.filter { SlotEligibility.fits(title: $0.title, tags: $0.tags, meal: target.slot) }
            guard !fitting.isEmpty else { return nil }
            return MealPlanGeneration.Suggestion(
                day: target.day, slot: target.slot, a: fitting[index % fitting.count].a, reason: reasons[index % reasons.count]
            )
        }
    }
}

/// One relay in memory, which answers as the scenario says.
@MainActor
private final class HarnessRelay {
    private let scenario: PlannerHarness.Scenario
    private var records: [NostrEvent] = []
    private var device: [String: NostrEvent] = [:]
    /// The other device's version, which turns up at the check before a save.
    private var changed: NostrEvent?

    init(scenario: PlannerHarness.Scenario) { self.scenario = scenario }

    func seed(_ keypair: Keypair) async {
        let week = PlannerHarness.weekId
        guard scenario != .empty, scenario != .notConfirmed else { return }
        var json = HarnessRecipes.plan(week).json
        if scenario == .readOnly { json["schemaVersion"] = .int(2) }
        guard var text = try? MealPlanSchema.serialize(MealPlan(json: json)) else { return }
        if scenario == .locked { text = "[]" }
        guard let content = try? await MealPlanCrypto.signer.encrypt(keypair, text),
              let event = try? await MealPlanCrypto.signer.sign(
                  keypair, MealPlanEvents.tags(for: week), content, 1_766_000_000
              ) else { return }
        records = [event]
        if scenario == .conflict {
            let other = PlannerMutations.setSlot(
                PlannerMutations.setSlot(MealPlan(json: json), .fri, .snack, to: PlannerMutations.textSlot("Fruit")),
                .thu, .lunch, to: PlannerMutations.textSlot("Salad")
            )
            if let text = try? MealPlanSchema.serialize(other),
               let content = try? await MealPlanCrypto.signer.encrypt(keypair, text) {
                changed = try? await MealPlanCrypto.signer.sign(
                    keypair, MealPlanEvents.tags(for: week), content, 1_766_000_100
                )
            }
        }
        if scenario == .notConfirmedPlan { device[week] = event }
    }

    private var keepsUnsent: Bool { scenario == .closed || scenario == .reopened }
    private var answers: Bool { scenario != .notConfirmed && scenario != .notConfirmedPlan }

    var environment: PlannerEnvironment {
        let url = "wss://harness.invalid"
        return PlannerEnvironment(
            // No answer at all, so those weeks don't load.
            relays: { [self] _ in answers ? PlannerRelays(own: [url], extra: []) : nil },
            reader: PlannerRelayReader(
                transport: PlannerRelayTransport(
                    subscribe: { [self] _, _, filter, sink in
                        if scenario == .conflict, let changed, filter.dTags?.count == 1 { records.append(changed) }
                        for event in records where filter.dTags?.contains(where: { ["d", $0] == event.tags.first }) == true {
                            sink.onEvent(event, url)
                        }
                        sink.onEose(url)
                    },
                    connected: { _ in [url] },
                    unsubscribe: { _ in }
                ),
                clock: .live
            ),
            publish: { [self] event, _ in
                if scenario == .notSaved || scenario == .closed { return [] }
                records.append(event)
                return [url]
            },
            crypto: MealPlanCrypto(
                encrypt: { [self] keypair, text in
                    if scenario == .signerRefused { throw MealPlanCrypto.SignerRefused() }
                    return try await MealPlanCrypto.signer.encrypt(keypair, text)
                },
                decrypt: MealPlanCrypto.signer.decrypt,
                sign: MealPlanCrypto.signer.sign
            ),
            deviceCopies: { [self] _ in device },
            keepDeviceCopy: { _ in },
            unsent: { [self] in keepsUnsent ? try MealPlanUnsent.load($0) : [:] },
            keepUnsent: { [self] in if keepsUnsent { MealPlanUnsent.save($0, for: $1) } },
            silentRelays: { PlannerSilentRelays.of($0) },
            isSignedIn: { _ in true },
            now: { 1_766_100_000 },
            clock: .live
        )
    }
}

@MainActor
private enum HarnessRecipes {
    static let author = String(repeating: "c4", count: 32)

    private static let titles: [(String, UIColor)] = [
        ("Shakshuka", .systemOrange), ("Tuscan Peposo", .systemBrown), ("Miso Butter Noodles", .systemYellow),
        ("Charred Corn Salad", .systemGreen), ("Lemon Olive Oil Cake", .systemTeal),
        ("Slow-Roasted Tomato and Fennel Soup with Garlic Toasts", .systemRed),
    ]

    private static func dTag(_ title: String) -> String { title.lowercased().replacingOccurrences(of: " ", with: "-") }
    private static func address(_ title: String) -> String { "30023:\(author):\(dTag(title))" }

    static let events: [NostrEvent] = titles.enumerated().map { index, item in
        let url = "https://harness.invalid/planner-\(index).jpg"
        if let parsed = URL(string: url) {
            let size = CGSize(width: 160, height: 160)
            let photo = UIGraphicsImageRenderer(size: size).image { context in
                item.1.setFill()
                context.fill(CGRect(origin: .zero, size: size))
                UIColor.white.withAlphaComponent(0.5).setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 30, y: 30, width: 100, height: 100))
            }
            DecodedImageCache.storeStatic(
                photo, for: InlineMediaLoader.staticKey(url: parsed, maxPixelSize: PlannerThumbnail.pixels)
            )
        }
        return NostrEvent(
            id: String(format: "%064x", index + 1), pubkey: author, kind: RecipeParser.recipeKind,
            createdAt: 1_760_000_000 - index,
            tags: [["d", dTag(item.0)], ["title", item.0], ["image", url], ["t", "zapcooking"]],
            content: "## Ingredients\n\n- flour\n\n## Directions\n\n1. Mix.", sig: ""
        )
    }

    static func plan(_ week: String) -> MealPlan {
        func recipe(_ title: String) -> MealPlanJSON.Object { PlannerMutations.recipeSlot(a: address(title), title: title) }
        func text(_ text: String) -> MealPlanJSON.Object { PlannerMutations.textSlot(text) }
        let edits: [PlannerEdit] = [
            .weekNotes("Use up the fennel. Guests on Saturday."),
            .setSlot(.mon, .breakfast, text("Overnight oats")),
            .setSlot(.mon, .dinner, recipe("Tuscan Peposo")),
            .setSlot(.tue, .lunch, text("Leftovers")),
            .setSlot(.tue, .dinner, recipe("Miso Butter Noodles")),
            .setSlot(.thu, .dinner, recipe("Slow-Roasted Tomato and Fennel Soup with Garlic Toasts")),
            .setSlot(.fri, .breakfast, recipe("Shakshuka")),
            .setSlot(.fri, .lunch, recipe("Charred Corn Salad")),
            .setSlot(.fri, .dinner, text("Eating out")),
            .dayNotes(.fri, "Book a table for 7."),
            .setSlot(.sat, .snack, recipe("Lemon Olive Oil Cake")),
        ]
        return edits.reduce(MealPlanSchema.empty(weekId: week, now: 1_766_000_000)) { $1.apply(to: $0) }
    }

    static func bookmarks(_ scenario: PlannerHarness.Scenario, _ keypair: Keypair) -> RecipeBookmarkRepository {
        // The last one isn't in `events`, so it can't be found.
        let addresses = titles.map { address($0.0) } + [address("grandmas lost pie")]
        let isEmpty = scenario == .savedFailed || scenario == .savedEmpty
        let list = NostrEvent(
            id: String(repeating: "b", count: 64), pubkey: keypair.pubkey, kind: RecipeBookmarkRepository.listKind,
            createdAt: 1_760_000_000,
            tags: [["d", RecipeBookmarkRepository.defaultListDTag], ["title", "Saved"]] + addresses.map { ["a", $0] },
            content: "", sig: ""
        )
        return RecipeBookmarkRepository(env: .init(
            confirmList: { _, _ in .unconfirmed },
            cachedList: { _, _ in nil },
            cachedLists: { _ in [] },
            persist: { _ in },
            sign: { _, _, _, _ in throw CancellationError() },
            publish: { _ in },
            readRelays: { _ in [] },
            nowMs: { 0 },
            fetchLists: { _, _ in
                .init(events: isEmpty ? [] : [list], confirmed: scenario != .savedFailed)
            }
        ))
    }
}
#endif
