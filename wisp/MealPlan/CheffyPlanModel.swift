import Foundation
import Observation

/// Plan with Cheffy: Cook+ only, so it's shown on the US App Store only.
enum CheffyPlanGate {
    @MainActor
    static func visible(
        canSign: Bool,
        flagEnabled: Bool = FeatureFlags.cheffyMealPlanEnabled,
        plannerEnabled: Bool = FeatureFlags.mealPlannerEnabled,
        isUSStorefront: Bool? = nil
    ) -> Bool {
        flagEnabled && plannerEnabled && canSign && (isUSStorefront ?? CookPlusRegion.shared.isUSStorefront)
    }
}

/// What the person filled in.
struct CheffyPlanForm: Equatable {
    private(set) var meals: [MealSlotKey] = [.dinner]
    private(set) var days = MealPlanDayKey.allCases
    private(set) var styles: [MealPlanGeneration.Style] = []
    var maxMinutes = ""
    var servings = ""
    var avoid = ""
    var notes = ""
    var source = MealPlanGeneration.Source.all
    var strategy = MealPlanGeneration.Strategy.fillEmpty

    // The last meal and the last day stay on. The order is always that of the week.
    mutating func toggle(_ meal: MealSlotKey) { meals = Self.toggled(meal, in: meals) }
    mutating func toggle(_ day: MealPlanDayKey) { days = Self.toggled(day, in: days) }
    mutating func toggle(_ style: MealPlanGeneration.Style) {
        styles = MealPlanGeneration.Style.allCases.filter { styles.contains($0) != ($0 == style) }
    }

    private static func toggled<Key: CaseIterable & Equatable>(_ key: Key, in chosen: [Key]) -> [Key] {
        let next = Key.allCases.filter { chosen.contains($0) != ($0 == key) }
        return next.isEmpty ? chosen : next
    }

    var preferences: MealPlanGeneration.Preferences {
        let avoided = MealPlanGeneration.avoided(avoid)
        let notes = MealPlanGeneration.capped(WebText.trim(notes), MealPlanGeneration.maxNotes)
        return MealPlanGeneration.Preferences(
            styles: styles.map(\.rawValue),
            maxMinutes: MealPlanGeneration.number(maxMinutes),
            servings: MealPlanGeneration.number(servings),
            excludeIngredients: avoided.isEmpty ? nil : avoided,
            notes: notes.isEmpty ? nil : notes
        )
    }
}

nonisolated enum CheffyPlanStep: Equatable {
    /// Checking the membership, before showing anything.
    case opening
    case form
    case askingConsent
    case working
    case preview
    case membersOnly
    case problem(CheffyPlanProblem)
    case closed
}

/// One go at Plan with Cheffy, from opening the sheet to closing it. Port of Android
/// `CheffyPlanViewModel.kt`.
///
/// It belongs to one account's `PlannerStore` and one week. Closing it, changing
/// account and signing out all end it, and an answer that comes after that is dropped.
/// Nothing is ever sent twice by itself.
@Observable
@MainActor
final class CheffyPlanModel: Identifiable {

    struct Environment {
        var isVisible: (Keypair) -> Bool = { CheffyPlanGate.visible(canSign: Signer.canSign($0)) }
        var activePubkey: () -> String? = { NostrKey.load()?.pubkey }
        var consent = AiConsentStore()
        var readMembership: (Nip98Signing) async throws -> MembershipStatus = {
            try await ZapCookingApi.checkMembershipStatus(signer: $0)
        }
        var loadRecipes: (MealPlanGeneration.Source, _ pubkey: String) async -> MealPlanRecipes = {
            await MealPlanRecipeSource().load($0, pubkey: $1)
        }
        var send: (MealPlanGeneration.Request, Nip98Signing) async -> MealPlanReply = {
            await MealPlanService().plan($0, signer: $1)
        }
        /// Lets a recipe from the preview be opened without loading it again.
        var hold: (any RecipeHolder) -> Void = { RecipeRepository.shared.hold($0) }
        var random: any RandomNumberGenerator = SystemRandomNumberGenerator()
        var clock = PlannerClock.live
    }

    /// How long the form waits for the membership check. After that the server decides.
    static let membershipWait: TimeInterval = 8

    let weekId: String
    var form = CheffyPlanForm()
    private(set) var step = CheffyPlanStep.opening
    /// Shown on the form or the preview.
    private(set) var message: String?
    private(set) var meals: [MealPlanGeneration.Meal] = []
    /// Under the preview's title: meals left empty, recipes that couldn't be loaded.
    private(set) var previewNotes: [String] = []
    /// The signer app is being asked.
    private(set) var isSigning = false
    /// The recipe opened from the preview. The sheet is away until it's closed.
    var viewing: RecipeRoute?

    @ObservationIgnored private weak var store: PlannerStore?
    @ObservationIgnored private let keypair: Keypair
    @ObservationIgnored private var env: Environment
    @ObservationIgnored private var membership: MembershipStatus?
    @ObservationIgnored private var request: MealPlanGeneration.Request?
    @ObservationIgnored private var events: [String: NostrEvent] = [:]
    @ObservationIgnored private var task: Task<Void, Never>?

    /// Starts the membership check.
    init(store: PlannerStore, weekId: String, env: Environment? = nil) {
        self.store = store
        self.weekId = weekId
        keypair = store.keypair
        self.env = env ?? Environment()
        start { await $0.open() }
    }

    /// Swiping down does nothing then: an answer can't be had back, and each one counts
    /// toward the limit.
    var blocksSwipe: Bool { step == .working || step == .preview }

    var canAdd: Bool { step == .preview && !meals.isEmpty }

    // MARK: - Steps

    /// A confirmed non-member is told right away, not after filling in the form.
    private func open() async {
        let signer = self.signer()
        membership = await env.clock.within(Self.membershipWait) { [env] in try? await env.readMembership(signer) } ?? nil
        guard goOn() else { return }
        step = isConfirmedNonMember(membership) ? .membersOnly : .form
    }

    /// The button, and Try again.
    func submit() {
        switch step {
        case .form, .problem: break
        default: return
        }
        guard goOn(), env.isVisible(keypair) else { return close() }
        guard let store, store.canEdit(weekId), let plan = store.weeks[weekId]?.plan else {
            return backToForm(store?.conflicts[weekId] == nil
                ? PlannerText.cannotEdit(store?.weeks[weekId]) : CheffyPlanText.chooseFirst)
        }
        let preferences = form.preferences
        let taken = MealPlanGeneration.occupied(in: plan, days: form.days, meals: form.meals)
        let request = MealPlanGeneration.Request(
            weekId: weekId, days: form.days.map(\.rawValue), mealSlots: form.meals.map(\.rawValue),
            strategy: form.strategy.rawValue, candidates: [], preferences: preferences,
            occupiedSlots: taken.isEmpty ? nil : taken
        )
        guard !request.targets.isEmpty else { return backToForm(CheffyPlanText.allTaken) }
        self.request = request
        message = nil
        step = .working
        start { await $0.askOrPlan() }
    }

    private func askOrPlan() async {
        // The membership was read when the sheet opened.
        let decision = await env.consent.preflight(pubkey: keypair.pubkey) { [membership] in
            guard let membership else { throw ZapCookingApiError.transport("not read") }
            return membership
        }
        guard goOn() else { return }
        switch decision {
        case .send: await plan()
        case .ask: step = .askingConsent
        case .notMember: step = .membersOnly
        }
    }

    func allowConsent() {
        guard step == .askingConsent, goOn() else { return }
        env.consent.grant(pubkey: keypair.pubkey)
        step = .working
        start { await $0.plan() }
    }

    func declineConsent() {
        if step == .askingConsent { backToForm() }
    }

    private func plan() async {
        guard var request else { return }
        let found = await env.loadRecipes(form.source, keypair.pubkey)
        guard goOn() else { return }

        let filter = MealPlanGeneration.Filter(
            maxMinutes: request.preferences.maxMinutes, avoid: request.preferences.excludeIngredients ?? [],
            styles: form.styles, meals: request.mealSlots
        )
        request.candidates = MealPlanGeneration.choose(found.candidates.map(\.recipe), filter, using: &env.random)
        guard !request.candidates.isEmpty else {
            step = .problem(found.failed.isEmpty ? .noneFit(form.meals) : .recipesNotLoaded)
            return
        }

        let signer = ObservedSigner(delegate: self.signer()) { [weak self] in self?.isSigning = $0 }
        let reply = await env.send(request, signer)
        guard goOn() else { return }
        switch reply {
        case .plan(let suggestions):
            guard let meals = try? MealPlanGeneration.check(suggestions, against: request) else {
                step = .problem(.noPlan)
                return
            }
            show(meals, of: request, from: found)
        case .forbidden:
            let status = try? await env.readMembership(self.signer())
            guard goOn() else { return }
            step = isConfirmedNonMember(status) ? .membersOnly : .problem(.unavailable)
        case .noneFit: step = .problem(.noneFit(form.meals))
        case .problem(let problem): step = .problem(problem)
        case .accountChanged: close()
        }
    }

    private func show(_ meals: [MealPlanGeneration.Meal], of request: MealPlanGeneration.Request, from found: MealPlanRecipes) {
        let byAddress = Dictionary(found.candidates.map { ($0.a, $0) }) { first, _ in first }
        self.meals = meals.map { meal in
            var meal = meal
            meal.image = byAddress[meal.a]?.image
            return meal
        }
        events = Dictionary(meals.compactMap { byAddress[$0.a] }.map { ($0.a, $0.event) }) { first, _ in first }
        env.hold(self)
        previewNotes = [
            SlotEligibility.coverageMessage(request.mealSlots, found: meals.count, requested: request.targets.count),
            found.failed.isEmpty ? nil : CheffyPlanText.someNotLoaded,
        ].compactMap { $0 }
        message = nil
        step = .preview
    }

    // MARK: - Preview

    func remove(_ meal: MealPlanGeneration.Meal) {
        if step == .preview { meals.removeAll { $0.id == meal.id } }
    }

    func view(_ meal: MealPlanGeneration.Meal) {
        guard step == .preview, let parts = RecipeBookmarkRepository.parseCoordinate(meal.a) else { return }
        viewing = RecipeRoute(author: parts.pubkey, dTag: parts.dTag)
    }

    /// Edit preferences, and Back. Keeps the choices and drops the preview.
    func editPreferences() {
        switch step {
        case .preview, .problem: backToForm()
        default: break
        }
    }

    /// One change and one save for all the meals. It closes when they're added.
    func add() {
        guard canAdd, goOn(), let store else { return }
        let replaces = request?.strategy == MealPlanGeneration.Strategy.replaceSelected.rawValue
        let edits = meals.map { meal -> PlannerEdit in
            let entry = PlannerMutations.recipeSlot(a: meal.a, title: meal.title)
            return replaces ? .setSlot(meal.day, meal.slot, entry) : .fillSlot(meal.day, meal.slot, entry)
        }
        if store.edit(weekId, edits) { return close() }
        message = store.canEdit(weekId) ? CheffyPlanText.alreadyPlanned : CheffyPlanText.cannotAdd
    }

    // MARK: - Ending

    func close() {
        task?.cancel()
        task = nil
        step = .closed
        isSigning = false
        meals = []
        events = [:]
        if store?.cheffy === self { store?.cheffy = nil }
    }

    private func backToForm(_ message: String? = nil) {
        step = .form
        self.message = message
        meals = []
        events = [:]
        previewNotes = []
    }

    // MARK: - Helpers

    private func start(_ work: @escaping @MainActor (CheffyPlanModel) async -> Void) {
        task?.cancel()
        task = Task { [weak self] in
            if let self { await work(self) }
        }
    }

    /// Called after every wait. False when this was closed or another account is active.
    private func goOn() -> Bool {
        guard !Task.isCancelled, step != .closed else { return false }
        if env.activePubkey() == keypair.pubkey { return true }
        close()
        return false
    }

    private func signer() -> ActiveAccountSigner {
        let pubkey = keypair.pubkey
        return ActiveAccountSigner(delegate: LocalNip98Signer(keypair: keypair)) { [env] in env.activePubkey() == pubkey }
    }

    private func isConfirmedNonMember(_ status: MembershipStatus?) -> Bool {
        AiConsent.preflight(forMembership: status) == .notMember
    }
}

extension CheffyPlanModel: RecipeHolder {
    func heldRecipe(_ coordinate: String) -> NostrEvent? { events[coordinate] }

    func dropRecipe(_ coordinate: String) {
        events[coordinate] = nil
        meals.removeAll { $0.a == coordinate }
    }
}

/// What Plan with Cheffy says. Wording is Android's `cheffy_plan_*` unless the spec
/// changed it.
nonisolated enum CheffyPlanText {
    static let title = "Plan with Cheffy"
    static let workingBody = "Finding real Zap Cooking recipes, then lining up the week."
    static let signing = "Waiting for your signer to approve…"
    static let signingBody = "Using a remote signer? This can take a few seconds."
    static let membersTitle = "Cheffy comes with Cook+"
    static let membersBody = "Cheffy plans your week from real Zap Cooking recipes — then you approve before anything lands on the planner."
    static let avoidExample = "e.g. mushrooms, olives"
    static let avoidWarning = "Cheffy can miss things. If you have an allergy, check every recipe yourself."
    static let allTaken = "Those slots already have meals. Switch to replace, or pick empty days."
    static let someNotLoaded = "Some recipes couldn't be loaded, so Cheffy chose from the rest."
    static let alreadyPlanned = "Those meals are already planned now, so nothing was added."
    static let cannotAdd = "This week can't be edited right now, so nothing was added."
    /// Another device changed the same meal, and the planner asks about it behind this sheet.
    static let chooseFirst = "This week was changed here and somewhere else. Close this and choose which version to keep first."
    static let previewEmpty = "Cheffy did not keep any meals in this preview."

    static func problem(_ problem: CheffyPlanProblem) -> String {
        switch problem {
        case .unavailable: "Cheffy isn't available right now. Try again in a bit."
        case .busy: "Cheffy is a little busy. Try again in a bit."
        case .unsigned: "That didn't go through because it wasn't signed. Try again when you're ready."
        case .noPlan: "Cheffy couldn't make a plan this time. Try again, or change your preferences."
        case .offline: "Network error — check your connection and try again."
        case .timedOut: "Cheffy took too long. Try again."
        case .noneFit(let meals): SlotEligibility.noneMessage(meals.map(\.rawValue))
        case .recipesNotLoaded: "Cheffy couldn't load your recipes. Check your connection and try again."
        }
    }

    /// "Monday dinner, Salmon"
    static func spoken(_ meal: MealPlanGeneration.Meal) -> String { PlannerText.spoken(meal.day, meal.slot, meal.title) }

    /// What VoiceOver says when the sheet moves on by itself. Nil = nothing.
    static func announcement(_ step: CheffyPlanStep, meals: Int, notes: [String]) -> String? {
        switch step {
        case .working: workingBody
        case .preview: (["Cheffy's plan is ready. \(meals) \(meals == 1 ? "meal" : "meals")."] + notes).joined(separator: " ")
        case .membersOnly: membersTitle
        case .problem(let problem): self.problem(problem)
        case .opening, .form, .askingConsent, .closed: nil
        }
    }

    static func source(_ source: MealPlanGeneration.Source) -> String {
        switch source {
        case .all: "All available sources"
        case .myRecipes: "My Recipes"
        case .saved: "Saved Recipes"
        case .explore: "Explore Zap Cooking"
        }
    }
}
