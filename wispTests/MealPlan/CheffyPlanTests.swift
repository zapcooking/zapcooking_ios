import Foundation
import Testing
@testable import wisp

/// Spec PR 5, the steps from the button to the planner (C3 to C14, C18, C22 to C33), on
/// the real store and save, with made-up recipes and answers.

private typealias G = MealPlanGeneration
private let author = String(repeating: "a", count: 64)
private let week = PlannerWorld.week

private func address(_ dTag: String) -> String { "30023:\(author):\(dTag)" }

private func candidate(_ dTag: String, _ title: String = "Dish", image: String? = nil) -> MealPlanCandidate {
    let tags = [["d", dTag], ["title", title], ["t", "zapcooking"]] + (image.map { [["image", $0]] } ?? [])
    return MealPlanCandidate(NostrEvent(
        id: "id-\(dTag)", pubkey: author, kind: 30023, createdAt: 1, tags: tags, content: "## Ingredients\n- rice", sig: ""
    ))!
}

private func meal(_ day: String, _ dTag: String = "one", slot: String = "dinner", reason: String? = nil) -> G.Suggestion {
    G.Suggestion(day: day, slot: slot, a: address(dTag), reason: reason)
}

@MainActor
private final class CheffyWorld {
    enum Step { case membership, recipes, send }

    let planner = PlannerWorld()
    let me: Keypair
    let store: PlannerStore
    let defaults: UserDefaults
    var active: String?
    var isVisible = true
    /// Nil: the check fails.
    var membership: MembershipStatus? = MembershipStatus(found: true, isActive: true, owner: true)
    var recipes = MealPlanRecipes(candidates: [candidate("one", "Salmon"), candidate("two", "Tacos"), candidate("a:b", "Stew")], failed: [])
    var reply = MealPlanReply.plan([meal("mon"), meal("tue", "two"), meal("wed", "a:b")])
    /// Runs just before each answer.
    var during: (Step) async -> Void = { _ in }
    private(set) var sent: [G.Request] = []
    private(set) var loads: [G.Source] = []
    private(set) var checks = 0

    static let nonMember = MembershipStatus(found: false, isActive: false, owner: true)

    init() throws {
        me = try planner.account()
        store = planner.store(me)
        active = me.pubkey
        defaults = try #require(UserDefaults(suiteName: "cheffy-\(UUID().uuidString)"))
    }

    var consent: AiConsentStore { AiConsentStore(defaults: defaults, version: 2) }

    var environment: CheffyPlanModel.Environment {
        CheffyPlanModel.Environment(
            isVisible: { [self] _ in isVisible },
            activePubkey: { [self] in active },
            consent: consent,
            readMembership: { [self] _ in
                checks += 1
                await during(.membership)
                guard let membership else { throw ZapCookingApiError.transport("down") }
                return membership
            },
            loadRecipes: { [self] source, _ in
                loads.append(source)
                await during(.recipes)
                return recipes
            },
            send: { [self] request, _ in
                sent.append(request)
                await during(.send)
                return reply
            },
            hold: { _ in },
            random: SeededRandom(state: 1),
            clock: planner.time.clock
        )
    }

    /// A saved week, loaded.
    func load(_ edits: PlannerEdit...) async throws {
        let saved = edits.reduce(MealPlanSchema.empty(weekId: week, now: 100)) { $1.apply(to: $0) }
        planner.put(try await planner.raw(me, at: 100, MealPlanSchema.serialize(saved)))
        await planner.time.finish { [store] in await store.load() }
        #expect(store.weeks[week]?.canMutate == true)
    }

    func open() async -> CheffyPlanModel {
        let model = CheffyPlanModel(store: store, weekId: week, env: environment)
        store.cheffy = model
        await planner.time.run(until: { model.step != .opening })
        return model
    }

    /// Taps the button and waits for whatever comes next.
    func submit(_ model: CheffyPlanModel) async {
        model.submit()
        await planner.time.run(until: { model.step != .working })
    }

    /// Open, filled in and allowed, up to the preview.
    func preview(_ form: (inout CheffyPlanForm) -> Void = { _ in }) async -> CheffyPlanModel {
        consent.grant(pubkey: me.pubkey)
        let model = await open()
        form(&model.form)
        await submit(model)
        return model
    }

    func saved() async throws -> MealPlan {
        await planner.time.run(until: { [store] in !store.hasUnsaved })
        let last = try #require(planner.published.last)
        return try #require(try await planner.plan(last, me))
    }
}

private extension MealPlan {
    func address(_ day: MealPlanDayKey, _ slot: MealSlotKey = .dinner) -> String? { self.slot(day, slot)?["a"]?.stringValue }
}

@MainActor
struct CheffyPlanModelTests {

    // MARK: Who sees it (C3, C4)

    @Test func gate() {
        func visible(_ sign: Bool, _ flag: Bool, _ planner: Bool, _ us: Bool) -> Bool {
            CheffyPlanGate.visible(canSign: sign, flagEnabled: flag, plannerEnabled: planner, isUSStorefront: us)
        }
        #expect(visible(true, true, true, true))
        #expect(!visible(false, true, true, true) && !visible(true, false, true, true))
        #expect(!visible(true, true, false, true) && !visible(true, true, true, false))
        #expect(!FeatureFlags.cheffyMealPlanEnabled, "off until Seth says so")
    }

    @Test func turnedOffWhileOpen_closesWithoutSending() async throws {
        let world = try CheffyWorld()
        try await world.load()
        let model = await world.open()
        world.isVisible = false
        model.submit()
        #expect(model.step == .closed && world.store.cheffy == nil)
        #expect(world.sent.isEmpty && world.loads.isEmpty)
    }

    // MARK: Membership and consent (C6 to C10)

    @Test func nonMember_isToldFirst() async throws {
        let world = try CheffyWorld()
        world.membership = CheffyWorld.nonMember
        try await world.load()
        let model = await world.open()
        #expect(model.step == .membersOnly)
        model.submit()
        #expect(model.step == .membersOnly && world.loads.isEmpty && world.sent.isEmpty)
    }

    @Test func membershipUnknown_showsTheForm() async throws {
        let world = try CheffyWorld()
        world.membership = nil
        try await world.load()
        #expect(await world.open().step == .form)
        // Nor does a check that never ends keep it waiting.
        world.membership = CheffyWorld.nonMember
        world.during = { step in if step == .membership { try? await world.planner.time.sleep(1000) } }
        let before = world.planner.time.time
        #expect(await world.open().step == .form)
        #expect(world.planner.time.time - before <= CheffyPlanModel.membershipWait + 1)
    }

    @Test(arguments: [0, 1, 2])
    func a403_needsTheSignedCheckToAgree(_ check: Int) async throws {
        let world = try CheffyWorld()
        try await world.load()
        world.reply = .forbidden
        let member = world.membership
        world.during = { step in
            if step == .send { world.membership = [member, nil, CheffyWorld.nonMember][check] }
        }
        let model = await world.preview()
        #expect(model.step == (check == 2 ? .membersOnly : .problem(.unavailable)))
        #expect(world.checks == 2 && world.sent.count == 1)
    }

    @Test func notNow_sendsNothingAndKeepsTheForm() async throws {
        let world = try CheffyWorld()
        try await world.load()
        let model = await world.open()
        model.form.avoid = "olives"
        model.form.toggle(.lunch)
        await world.submit(model)
        #expect(model.step == .askingConsent)
        #expect(world.loads.isEmpty && world.sent.isEmpty)
        let form = model.form
        model.declineConsent()
        await world.planner.time.run(5)
        #expect(model.step == .form && model.form == form && form.avoid == "olives")
        #expect(world.loads.isEmpty && world.sent.isEmpty)
        #expect(!world.consent.isGranted(pubkey: world.me.pubkey))
    }

    @Test func allow_sendsOnce() async throws {
        let world = try CheffyWorld()
        try await world.load()
        let model = await world.open()
        await world.submit(model)
        model.allowConsent()
        model.allowConsent()
        await world.planner.time.run(until: { model.step != .working })
        #expect(model.step == .preview)
        #expect(world.sent.count == 1 && world.checks == 1)
        #expect(world.consent.isGranted(pubkey: world.me.pubkey))
    }

    // MARK: Before sending (C11 to C14, C18)

    @Test func allTaken_stopsThere() async throws {
        let world = try CheffyWorld()
        try await world.load(.text(.mon, .dinner, "Soup"))
        let model = await world.open()
        for day in MealPlanDayKey.allCases where day != .mon { model.form.toggle(day) }
        model.submit()
        #expect(model.step == .form && model.message == CheffyPlanText.allTaken)
        #expect(world.loads.isEmpty && world.sent.isEmpty)
        model.form.strategy = .replaceSelected
        await world.submit(model)
        #expect(model.step == .askingConsent && model.message == nil)
    }

    @Test func nothingFits_orNothingLoaded() async throws {
        let world = try CheffyWorld()
        try await world.load()
        world.recipes = MealPlanRecipes(candidates: [], failed: [])
        let none = await world.preview()
        #expect(none.step == .problem(.noneFit([.dinner])))
        world.recipes = MealPlanRecipes(candidates: [], failed: [.myRecipes, .saved, .explore])
        let failed = await world.preview()
        #expect(failed.step == .problem(.recipesNotLoaded))
        #expect(CheffyPlanText.problem(.recipesNotLoaded) != CheffyPlanText.problem(.noneFit([.dinner])))
        #expect(world.sent.isEmpty)
    }

    @Test func someNotLoaded_saysSo() async throws {
        let world = try CheffyWorld()
        try await world.load()
        world.recipes = MealPlanRecipes(candidates: [candidate("one")], failed: [.explore])
        world.reply = .plan(MealPlanDayKey.allCases.map { meal($0.rawValue) })
        let model = await world.preview()
        #expect(model.step == .preview && model.previewNotes == [CheffyPlanText.someNotLoaded])
    }

    @Test func request_hasNothingFromThePlan() async throws {
        let world = try CheffyWorld()
        try await world.load(
            .text(.mon, .dinner, "Secret soup"), .text(.mon, .lunch, "Secret bread"), .dayNotes(.tue, "Secret day"),
            .weekNotes("Secret week")
        )
        world.reply = .plan([meal("tue")])
        _ = await world.preview {
            $0.maxMinutes = "0"
            $0.servings = "4"
            $0.avoid = " Olives ; ,"
            $0.notes = "  Easy please "
        }
        let request = try #require(world.sent.first)
        #expect(request.occupiedSlots == [G.Slot("mon", "dinner")])
        #expect(request.preferences == G.Preferences(servings: 4, excludeIngredients: ["Olives"], notes: "Easy please"))
        let body = ZapCookingApi.encodeJSON(request)
        #expect(!body.contains("Secret") && !body.contains("null"))
    }

    @Test func form_keepsAtLeastOneMealAndDay_inTheWeeksOrder() {
        var form = CheffyPlanForm()
        #expect(form.meals == [.dinner] && form.days.count == 7 && form.styles.isEmpty)
        form.toggle(.dinner)
        #expect(form.meals == [.dinner])
        form.toggle(.breakfast)
        #expect(form.meals == [.breakfast, .dinner])
        form.toggle(G.Style.keto)
        form.toggle(G.Style.keto)
        #expect(form.styles.isEmpty)
        for typed in ["0", "abc", String(repeating: "9", count: 30)] {
            form.maxMinutes = typed
            #expect(form.preferences.maxMinutes == nil)
        }
        form.notes = String(repeating: "x", count: 900)
        #expect(form.preferences.notes?.count == 500)
    }

    // MARK: Answers (C21, C22)

    @Test func badPlan_isRejectedWhole() async throws {
        let world = try CheffyWorld()
        try await world.load()
        for bad in [meal("mon", "ghost"), meal("mon", slot: "lunch"), meal("tue"), meal("someday")] {
            world.reply = .plan([meal("tue"), bad])
            let model = await world.preview()
            #expect(model.step == .problem(.noPlan) && model.meals.isEmpty)
        }
        await world.planner.time.run(30)
        #expect(world.planner.published.isEmpty)
    }

    @Test func problem_isSentAgainOnlyWhenTapped() async throws {
        let world = try CheffyWorld()
        try await world.load()
        world.reply = .problem(.timedOut)
        let model = await world.preview()
        #expect(model.step == .problem(.timedOut))
        await world.planner.time.run(600)
        #expect(world.sent.count == 1)
        world.reply = .plan([meal("mon")])
        await world.submit(model)
        #expect(model.step == .preview && world.sent.count == 2)
    }

    @Test func tappingTwice_sendsOnce() async throws {
        let world = try CheffyWorld()
        try await world.load()
        world.consent.grant(pubkey: world.me.pubkey)
        let model = await world.open()
        model.submit()
        model.submit()
        await world.planner.time.run(until: { model.step != .working })
        #expect(model.step == .preview && world.sent.count == 1)
    }

    // MARK: Preview (C23, C31)

    @Test func preview() async throws {
        let world = try CheffyWorld()
        try await world.load()
        world.recipes = MealPlanRecipes(candidates: [candidate("one", "Salmon", image: "https://x.example/1.jpg"), candidate("a:b", "Stew")], failed: [])
        world.reply = .plan([meal("tue", "a:b"), meal("mon", reason: "Quick")])
        let model = await world.preview()
        #expect(model.meals.map(\.title) == ["Salmon", "Stew"])
        #expect(model.meals.first?.image == "https://x.example/1.jpg" && model.meals.first?.reason == "Quick")
        #expect(model.previewNotes == [try #require(SlotEligibility.coverageMessage(["dinner"], found: 2, requested: 7))])
        #expect(model.blocksSwipe)
        #expect(CheffyPlanText.spoken(model.meals[0]) == "Monday dinner, Salmon")

        // The recipe opens on the tab, and the preview waits for it.
        model.view(model.meals[1])
        #expect(model.viewing == RecipeRoute(author: author, dTag: "a:b"))
        #expect(model.heldRecipe(address("a:b"))?.id == "id-a:b")
        model.viewing = nil
        #expect(model.step == .preview && model.meals.count == 2)

        // Deleted by its author meanwhile.
        model.dropRecipe(address("a:b"))
        #expect(model.meals.map(\.title) == ["Salmon"])
        model.remove(model.meals[0])
        #expect(model.meals.isEmpty && !model.canAdd)
        model.add()
        #expect(model.step == .preview && !world.store.hasUnsaved)

        model.editPreferences()
        #expect(model.step == .form && !model.blocksSwipe && world.sent.count == 1)
    }

    @Test func onlyTheWaitAndThePreviewBlockSwiping() async throws {
        let world = try CheffyWorld()
        try await world.load()
        let model = await world.open()
        #expect(!model.blocksSwipe)
        world.consent.grant(pubkey: world.me.pubkey)
        world.during = { _ in #expect(model.blocksSwipe) }
        await world.submit(model)
        #expect(model.blocksSwipe)
    }

    // MARK: Adding (C16, C23 to C28, C33)

    @Test func add_isOneSave_withoutRemovedMealsReasonsOrPhotos() async throws {
        let world = try CheffyWorld()
        try await world.load(.dayNotes(.mon, "Guests"), .weekNotes("Use the fennel"), .text(.thu, .lunch, "Bread"))
        world.reply = .plan(["mon", "tue", "wed", "thu", "fri"].map { meal($0, $0 == "mon" ? "a:b" : "one", reason: "Because") })
        let model = await world.preview()
        model.remove(model.meals[1])
        model.remove(model.meals[1])
        model.add()
        #expect(model.step == .closed && world.store.cheffy == nil)
        let plan = try await world.saved()
        #expect(world.planner.published.count == 1)
        #expect(plan.address(.mon) == address("a:b") && plan.address(.thu) == address("one") && plan.address(.fri) == address("one"))
        #expect(plan.slot(.tue, .dinner) == nil && plan.slot(.wed, .dinner) == nil)
        let entry = try #require(plan.slot(.mon, .dinner))
        #expect(entry == PlannerMutations.recipeSlot(a: address("a:b"), title: "Stew"))
        let text = try MealPlanSchema.serialize(plan)
        #expect(!text.contains("Because") && text.contains("Guests") && text.contains("Use the fennel") && text.contains("Bread"))
    }

    /// C24
    @Test(arguments: [false, true])
    func fillEmpty_leavesWhatAnotherDeviceAdded(duringTheSave: Bool) async throws {
        let world = try CheffyWorld()
        try await world.load()
        world.reply = .plan([meal("mon"), meal("tue", "two")])
        let model = await world.preview()
        let other = try await world.planner.record(world.me, at: 200, .text(.tue, .dinner, "Mum's pie"))
        if !duringTheSave {
            world.planner.put(other)
            await world.planner.time.finish { await world.store.refresh() }
        }
        model.add()
        // Before the save reads the relays again.
        if duringTheSave { world.planner.put(other) }
        let plan = try await world.saved()
        #expect(plan.text(.tue, .dinner) == "Mum's pie")
        #expect(plan.address(.mon) == address("one"))
        #expect(world.planner.published.count == 1)
    }

    /// C25
    @Test func fillEmpty_allFilledSince() async throws {
        let world = try CheffyWorld()
        try await world.load()
        world.reply = .plan([meal("mon")])
        let model = await world.preview()
        world.store.edit(week, .text(.mon, .dinner, "Soup"))
        _ = try await world.saved()
        model.add()
        #expect(model.step == .preview && model.message == CheffyPlanText.alreadyPlanned)
        await world.planner.time.run(30)
        #expect(world.planner.published.count == 1, "only the soup")
    }

    /// C26
    @Test func replace_leavesRemovedMealsAsTheyWere() async throws {
        let world = try CheffyWorld()
        try await world.load(.text(.mon, .dinner, "Soup"), .text(.tue, .dinner, "Bread"))
        world.reply = .plan([meal("mon"), meal("tue", "two")])
        let model = await world.preview { $0.strategy = .replaceSelected }
        model.remove(model.meals[0])
        model.add()
        let plan = try await world.saved()
        #expect(plan.text(.mon, .dinner) == "Soup" && plan.address(.tue) == address("two"))
        #expect(world.sent.first?.strategy == "replace-selected")
    }

    /// C27
    @Test func readOnlyNow_addsNothing() async throws {
        let world = try CheffyWorld()
        try await world.load()
        let model = await world.preview()
        world.planner.put(try await world.planner.record(world.me, at: 300) { $0["schemaVersion"] = .int(2) })
        await world.planner.time.finish { await world.store.refresh() }
        #expect(world.store.weeks[week]?.canMutate == false)
        let meals = model.meals
        model.add()
        #expect(model.step == .preview && model.meals == meals && model.message == CheffyPlanText.cannotAdd)
        await world.planner.time.run(30)
        #expect(world.planner.published.isEmpty)
        model.editPreferences()
        model.submit()
        #expect(model.step == .form && model.message == PlannerText.cannotEdit(world.store.weeks[week]))
        #expect(world.sent.count == 1)
    }

    /// #301: the week was changed on another device too, and the cook hasn't chosen yet.
    @Test func weekWithAChoiceToMake_plansAndAddsNothing() async throws {
        let world = try CheffyWorld()
        try await world.load(.text(.mon, .dinner, "Old"))
        world.reply = .plan([meal("tue", "two")])
        let model = await world.preview()
        world.planner.put(try await world.planner.record(world.me, at: 300, .text(.mon, .dinner, "Web")))
        world.store.edit(week, .text(.mon, .dinner, "Phone"))
        await world.planner.time.run(until: { world.store.conflicts[week] != nil })
        model.add()
        #expect(model.step == .preview && model.message == CheffyPlanText.cannotAdd)
        model.editPreferences()
        model.submit()
        #expect(model.step == .form && model.message == CheffyPlanText.chooseFirst)
        #expect(world.sent.count == 1 && world.planner.publishAttempts == 0)

        await world.planner.time.finish { await world.store.keepMine(week) }
        await world.submit(model)
        #expect(model.step == .preview && model.message == nil)
        model.add()
        let plan = try await world.saved()
        #expect(plan.text(.mon, .dinner) == "Phone" && plan.address(.tue) == address("two"))
    }

    /// Meals that were added but not sent yet survive the app closing, and still only fill
    /// empty meals when they're sent.
    @Test func addedMeals_surviveClosing_andStillOnlyFill() async throws {
        let world = try CheffyWorld()
        try await world.load()
        world.reply = .plan([meal("mon"), meal("tue", "two")])
        let model = await world.preview()
        for relay in world.planner.relays.values { relay.reading = .down }
        model.add()
        world.store.end()
        for relay in world.planner.relays.values { relay.reading = .answers }
        world.planner.put(try await world.planner.record(world.me, at: 300, .text(.tue, .dinner, "Mum's pie")))
        let store = world.planner.store(world.me)
        await world.planner.time.finish { await store.load() }
        await world.planner.time.run(until: { !store.hasUnsaved })
        let plan = try #require(store.weeks[week]?.plan)
        #expect(plan.address(.mon) == address("one") && plan.text(.tue, .dinner) == "Mum's pie")
        #expect(store.conflicts.isEmpty && world.planner.published.count == 1)
    }

    /// C28
    @Test func aFailedSave_keepsTheMealsOnScreen() async throws {
        let world = try CheffyWorld()
        try await world.load()
        let model = await world.preview()
        for relay in world.planner.relays.values { relay.saving = .rejects }
        model.add()
        await world.planner.time.run(60)
        #expect(world.store.weeks[week]?.plan?.address(.mon) == address("one"))
        #expect(world.store.unsaved[week] != nil && world.store.unsaved[week] != .saving)
    }

    // MARK: Ending (C29, C30)

    enum Moment: CaseIterable { case opening, form, consent, loading, sending, preview }

    @Test(arguments: Moment.allCases)
    func anotherAccount_endsIt(_ moment: Moment) async throws {
        let world = try CheffyWorld()
        let other = try world.planner.account().pubkey
        try await world.load()
        func switchAccount() { world.active = other }
        world.during = { step in
            switch (step, moment) {
            case (.membership, .opening), (.recipes, .loading), (.send, .sending): switchAccount()
            default: break
            }
        }
        if moment != .consent { world.consent.grant(pubkey: world.me.pubkey) }
        let model = await world.open()
        if moment == .form { switchAccount() }
        await world.submit(model)
        if moment == .consent {
            #expect(model.step == .askingConsent)
            switchAccount()
            model.allowConsent()
        }
        if moment == .preview {
            #expect(model.step == .preview)
            switchAccount()
            model.add()
        }
        await world.planner.time.run(30)
        #expect(model.step == .closed && model.meals.isEmpty && world.store.cheffy == nil)
        #expect(world.sent.count == (moment == .sending || moment == .preview ? 1 : 0))
        #expect(world.planner.published.isEmpty)
        #expect(!world.consent.isGranted(pubkey: other))
    }

    @Test func leavingTheAccount_endsItWhereverItIs() async throws {
        let world = try CheffyWorld()
        let other = try world.planner.account()
        try await world.load()
        let session = PlannerSession(hooks: .init(
            makeStore: { [planner = world.planner] in planner.store($0) },
            isSignedIn: { _ in true }, isWatchOnly: { _ in false }, keepRunning: { {} }
        ))
        let store = try #require(session.store(for: world.me))
        let model = CheffyPlanModel(store: store, weekId: week, env: world.environment)
        store.cheffy = model
        _ = session.store(for: other)
        #expect(model.step == .closed && store.cheffy == nil)
    }

    @Test func closedWhileWorking_theOldAnswerNeverShows() async throws {
        let world = try CheffyWorld()
        try await world.load()
        world.consent.grant(pubkey: world.me.pubkey)
        world.during = { step in
            // Doesn't stop when cancelled, like an answer already on its way.
            if step == .send { for _ in 0..<500 { await Task.yield() } }
        }
        let old = await world.open()
        old.form.avoid = "olives"
        old.submit()
        await world.planner.time.run(until: { !world.sent.isEmpty })
        old.close()
        #expect(world.store.cheffy == nil)
        let new = await world.open()
        await world.planner.time.run(30)
        #expect(new.step == .form && new.meals.isEmpty && new.form == CheffyPlanForm())
        #expect(old.step == .closed && old.meals.isEmpty)
        #expect(world.store.cheffy === new && world.sent.count == 1)
    }

    // MARK: VoiceOver (C34)

    @Test func announcements() {
        func said(_ step: CheffyPlanStep, _ meals: Int = 0, _ notes: [String] = []) -> String? {
            CheffyPlanText.announcement(step, meals: meals, notes: notes)
        }
        #expect(said(.working) == CheffyPlanText.workingBody)
        #expect(said(.preview, 1) == "Cheffy's plan is ready. 1 meal.")
        #expect(said(.preview, 3, ["Note."]) == "Cheffy's plan is ready. 3 meals. Note.")
        #expect(said(.problem(.offline)) == CheffyPlanText.problem(.offline))
        #expect(said(.membersOnly) != nil && said(.form) == nil && said(.closed) == nil)
    }
}

// MARK: - The request

/// Answers with the next scripted reply and records what was sent.
private nonisolated final class MealPlanStub: URLProtocol, @unchecked Sendable {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var replies: [(status: Int, body: String)?] = []
    nonisolated(unsafe) private static var seen: [(url: String, authorization: String, body: Data)] = []
    nonisolated(unsafe) private static var failure = URLError.Code.timedOut

    /// Nil fails with `error`.
    static func script(_ replies: [(status: Int, body: String)?], error: URLError.Code = .timedOut) {
        lock.withLock { self.replies = replies; seen = []; failure = error }
    }
    static var requests: [(url: String, authorization: String, body: Data)] { lock.withLock { seen } }

    static func service() -> MealPlanService {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MealPlanStub.self]
        return MealPlanService(client: URLSession(configuration: configuration))
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if let stream = request.httpBodyStream {
            stream.open()
            var buffer = [UInt8](repeating: 0, count: 4096)
            while case let count = stream.read(&buffer, maxLength: buffer.count), count > 0 { body.append(buffer, count: count) }
            stream.close()
        }
        let (reply, failure) = Self.lock.withLock { () -> ((status: Int, body: String)?, URLError.Code) in
            Self.seen.append((
                request.url?.absoluteString ?? "", request.value(forHTTPHeaderField: "Authorization") ?? "", body
            ))
            return (Self.replies.isEmpty ? nil : Self.replies.removeFirst(), Self.failure)
        }
        guard let reply, let url = request.url,
              let response = HTTPURLResponse(url: url, statusCode: reply.status, httpVersion: nil, headerFields: nil)
        else {
            client?.urlProtocol(self, didFailWithError: URLError(failure))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private nonisolated struct Refusing: Nip98Signing {
    struct Refused: Error {}
    let pubkeyHex = String(repeating: "c", count: 64)
    func signEvent(kind: Int, content: String, tags: [[String]]) async throws -> NostrEvent { throw Refused() }
}

@MainActor
@Suite(.serialized)
struct MealPlanServiceTests {
    private static let success = #"{"ok":true,"plan":{"weekId":"2026-W50","meals":[{"day":"mon","slot":"dinner","a":"30023:x:a:b","title":"Server's","reason":"Quick"},{"day":"tue"}]}}"#

    private func request(_ notes: String) -> G.Request {
        G.Request(
            weekId: week, days: ["mon"], mealSlots: ["dinner"], strategy: "fill-empty",
            candidates: [candidate("a:b", "Stew", image: "https://x.example/photo.jpg").recipe],
            preferences: G.Preferences(notes: notes)
        )
    }

    private func person() throws -> Keypair { try PlannerWorld().account() }

    /// C16, C19
    @Test func theSignatureCoversTheExactBytes_andNothingExtraIsSent() async throws {
        MealPlanStub.script([(200, Self.success)])
        let person = try person()
        let reply = await MealPlanStub.service().plan(request("signed"), signer: LocalNip98Signer(keypair: person))
        #expect(reply == .plan([
            G.Suggestion(day: "mon", slot: "dinner", a: "30023:x:a:b", reason: "Quick"), G.Suggestion(day: "tue", slot: "", a: ""),
        ]))
        let sent = try #require(MealPlanStub.requests.first)
        #expect(sent.url == "https://zap.cooking/api/zappy/meal-plan")
        let encoded = try #require(Data(base64Encoded: sent.authorization.replacingOccurrences(of: "Nostr ", with: "")))
        let event = try #require(NostrEvent.fromJSON(String(decoding: encoded, as: UTF8.self)))
        #expect(event.pubkey == person.pubkey && event.hasValidSignature())
        #expect(event.tags.contains(["payload", Nip98.sha256Hex(sent.body)]))
        let json = try #require(try JSONSerialization.jsonObject(with: sent.body) as? [String: Any])
        #expect(Set(json.keys) == ["weekId", "days", "mealSlots", "strategy", "candidates", "preferences"])
        let recipe = try #require((json["candidates"] as? [[String: Any]])?.first)
        #expect(Set(recipe.keys) == ["a", "title", "tags", "ingredients"])
        #expect(recipe["a"] as? String == address("a:b"))
        let body = String(decoding: sent.body, as: UTF8.self)
        #expect(!body.contains(person.pubkey) && !body.contains("photo.jpg") && !body.contains("null"))
    }

    /// C22
    @Test func aTimeout_isNotSentAgain() async throws {
        let signer = LocalNip98Signer(keypair: try person())
        MealPlanStub.script([nil, (200, Self.success)])
        #expect(await MealPlanStub.service().plan(request("timeout"), signer: signer) == .problem(.timedOut))
        #expect(MealPlanStub.requests.count == 1)
        MealPlanStub.script([nil, (200, Self.success)], error: .notConnectedToInternet)
        #expect(await MealPlanStub.service().plan(request("offline"), signer: signer) == .problem(.offline))
        #expect(MealPlanStub.requests.count == 1)
    }

    @Test func nothingIsSentWhenSigningFailsOrTheAccountChanges() async throws {
        MealPlanStub.script([(200, Self.success)])
        let service = MealPlanStub.service()
        let watchOnly = Keypair(privkey: "", pubkey: author)
        #expect(await service.plan(request("a"), signer: LocalNip98Signer(keypair: watchOnly)) == .problem(.unsigned))
        #expect(await service.plan(request("b"), signer: Refusing()) == .problem(.unsigned))
        let switched = ActiveAccountSigner(delegate: LocalNip98Signer(keypair: try person())) { false }
        #expect(await service.plan(request("c"), signer: switched) == .accountChanged)
        #expect(MealPlanStub.requests.isEmpty)
    }

    @Test func observedSigner_saysWhenItAsks() async throws {
        var said: [Bool] = []
        let signer = ObservedSigner(delegate: LocalNip98Signer(keypair: try person())) { said.append($0) }
        _ = try await signer.signEvent(kind: 27235, content: "", tags: [])
        #expect(said == [true, false])
        _ = try? await ObservedSigner(delegate: Refusing()) { said.append($0) }.signEvent(kind: 27235, content: "", tags: [])
        #expect(said == [true, false, true, false])
    }

    @Test func map() {
        func map(_ status: Int, _ body: String = "") -> MealPlanReply { MealPlanService.map(status: status, body: Data(body.utf8)) }
        #expect(map(401) == .problem(.unsigned))
        #expect(map(403, #"{"ok":false,"error":"Members only","code":"NOT_MEMBER"}"#) == .forbidden)
        #expect(map(429) == .problem(.busy))
        #expect(map(422, #"{"ok":false,"error":"x","code":"no-candidates"}"#) == .noneFit)
        #expect(map(500, #"{"ok":false,"error":"Unable to verify membership"}"#) == .problem(.unavailable))
        #expect(map(503, #"{"ok":false,"error":"x","code":"TRY_AGAIN"}"#) == .problem(.unavailable))
        #expect(map(502, "<html>") == .problem(.noPlan) && map(400) == .problem(.noPlan))
        for body in ["", "[]", #"{"ok":true}"#, #"{"ok":true,"plan":{}}"#, #"{"ok":true,"plan":{"meals":[1]}}"#,
                     Self.success.replacingOccurrences(of: "true", with: "false")] {
            #expect(map(200, body) == .problem(.noPlan), "\(body)")
        }
    }
}
