import Foundation
import Testing
@testable import wisp

/// Spec PR 5, the parts without a screen: C1, C2, C13 to C17, C20, C21 and C32. Ported
/// from Android `SlotEligibilityTest`, `MealPlanGenerationTest` and
/// `MealPlanCandidatesTest`, with colon d-tags and "couldn't load" as iOS wants them.

private typealias G = MealPlanGeneration
private let author = String(repeating: "a", count: 64)
private func address(_ dTag: String) -> String { "30023:\(author):\(dTag)" }

private func recipe(
    _ dTag: String, _ title: String, tags: [String] = [], ingredients: [String] = [], prep: String? = nil, cook: String? = nil
) -> G.Recipe {
    G.Recipe(a: address(dTag), title: title, tags: tags, ingredients: ingredients, prepTime: prep, cookTime: cook)
}

/// Always the same numbers for the same seed.
struct SeededRandom: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return state ^ (state >> 29)
    }
}

private func choose(_ recipes: [G.Recipe], _ filter: G.Filter = .init(), seed: UInt64 = 1) -> [G.Recipe] {
    var random = SeededRandom(state: seed)
    return G.choose(recipes, filter, using: &random)
}

struct SlotEligibilityTests {
    private func strings(_ json: MealPlanJSON?) -> [String] { json?.items.compactMap(\.stringValue) ?? [] }
    private func integer(_ json: MealPlanJSON?) throws -> Int { try #require(json?.secondsValue) }

    /// C1
    @Test func everyFixtureCase() throws {
        let fixture = try MealPlanFixtures.load("mealplan-eligibility.vectors")
        #expect(Set(try #require(fixture.objectValue).keys) == [
            "description", "isRecipeEligibleForSlot", "eligibleSlotsForRecipe", "restrictCandidatesToRequestedSlots",
            "insufficientSlotCoverageMessage", "noEligibleRecipesMessage",
        ], "a new list of cases needs a test")

        let single = try #require(fixture["isRecipeEligibleForSlot"]?.items)
        #expect(single.count == 36)
        for item in single {
            let fits = SlotEligibility.fits(
                title: try #require(item["title"]?.stringValue), tags: strings(item["tags"]),
                meal: try #require(item["slot"]?.stringValue)
            )
            #expect(fits == item["expected"]?.flag, "\(item["id"]?.stringValue ?? "")")
        }
        let meals = try #require(fixture["eligibleSlotsForRecipe"]?.items)
        #expect(meals.count == 4)
        for item in meals {
            let found = SlotEligibility.meals(title: try #require(item["title"]?.stringValue), tags: strings(item["tags"]))
            #expect(found.map(\.rawValue) == strings(item["expected"]), "\(item["id"]?.stringValue ?? "")")
        }
        let lists = try #require(fixture["restrictCandidatesToRequestedSlots"]?.items)
        #expect(lists.count == 5)
        for item in lists {
            let kept = try #require(item["candidates"]?.items).filter {
                SlotEligibility.fitsAny(
                    title: $0["title"]?.stringValue ?? "", tags: strings($0["tags"]), meals: strings(item["mealSlots"])
                )
            }
            #expect(kept.compactMap { $0["id"]?.stringValue } == strings(item["expected"]), "\(item["id"]?.stringValue ?? "")")
        }
        let coverage = try #require(fixture["insufficientSlotCoverageMessage"]?.items)
        #expect(coverage.count == 12)
        for item in coverage {
            let message = SlotEligibility.coverageMessage(
                strings(item["mealSlots"]), found: try integer(item["found"]), requested: try integer(item["requested"])
            )
            #expect(message == item["expected"]?.stringValue, "\(item["id"]?.stringValue ?? "")")
        }
        let none = try #require(fixture["noEligibleRecipesMessage"]?.items)
        #expect(none.count == 5)
        for item in none {
            #expect(SlotEligibility.noneMessage(strings(item["mealSlots"])) == item["expected"]?.stringValue)
        }
    }
}

struct MealPlanGenerationTests {

    @Test func addresses() {
        for bad in [
            "1:\(author):pasta", "30024:\(author):pasta", "30023:\(author)", "30023::pasta", "30023:\(author):", "",
        ] { #expect(!G.isRecipeAddress(bad), "\(bad)") }
        #expect(G.isRecipeAddress(address("pasta")))
        #expect(G.isRecipeAddress(address("foo:bar")), "web takes these since Oct 23")
        #expect(G.isRecipeAddress(address(":")))
        #expect(choose([recipe("ok", "Ok")] + ["1:\(author):x", "30023:\(author)"].map { G.Recipe(a: $0, title: "No") })
            .map(\.a) == [address("ok")])
    }

    @Test func capAt48_inTheOriginalOrder() {
        let many = (1...50).map { recipe("r\($0)", "Recipe \($0)") }
        #expect(choose(many) == Array(many.prefix(48)))
        #expect(choose(many, .init(limit: 0)).isEmpty)
        #expect(choose(many, .init(limit: -1)).isEmpty)
    }

    /// C20. The expected list is worked out without the app's sort.
    @Test func ties_keepTheirOrder() {
        let many = (0..<200).map { i in
            recipe("r\(i)", i % 3 == 0 ? "Dinner \(i)" : "Dish \(i)", ingredients: i % 2 == 0 ? ["rice"] : [])
        }
        func score(_ i: Int) -> Int { (i % 3 == 0 ? 2 : 0) + (i % 2 == 0 ? 1 : 0) }
        let expected = (0...3).reversed().flatMap { wanted in many.indices.filter { score($0) == wanted } }.prefix(48)
        for seed in [1, 2] as [UInt64] {
            let kept = choose(many, .init(meals: ["dinner"]), seed: seed)
            #expect(kept.map(\.a) == expected.map { many[$0].a })
        }
    }

    @Test func targets() {
        func request(_ strategy: G.Strategy = .fillEmpty, taken: [G.Slot]? = nil, fill: [G.Slot]? = nil) -> G.Request {
            G.Request(
                weekId: "2026-W29", days: ["mon", "tue"], mealSlots: ["lunch", "dinner"], strategy: strategy.rawValue,
                candidates: [], occupiedSlots: taken, fillSlots: fill
            )
        }
        let taken = [G.Slot("mon", "dinner")]
        #expect(request(taken: taken).targets == [G.Slot("mon", "lunch"), G.Slot("tue", "lunch"), G.Slot("tue", "dinner")])
        #expect(request(.replaceSelected, taken: taken).targets.count == 4)
        let fill = [G.Slot("wed", "lunch"), G.Slot("fri", "dinner"), G.Slot("wed", "lunch"), G.Slot("fri", "tea")]
        #expect(request(fill: fill).targets == [G.Slot("wed", "lunch"), G.Slot("fri", "dinner")])
    }

    @Test func occupiedMeals() {
        let plan = [
            PlannerEdit.text(.mon, .dinner, "Pizza"), .text(.wed, .dinner, "Rice"), .dayNotes(.tue, "Out"),
        ].reduce(MealPlanSchema.empty(weekId: "2026-W29")) { $1.apply(to: $0) }
        #expect(G.occupied(in: plan, days: [.mon, .tue], meals: [.lunch, .dinner]) == [G.Slot("mon", "dinner")])
    }

    @Test func minutes() {
        let cases: [(String?, Int?)] = [
            ("45", 45), ("1 hr 15 min", 75), ("1.5 hours", 90), ("2h", 120), ("10m", 10), ("about an hour", nil),
            ("", nil), ("0", nil), (nil, nil), ("30-40 min", 40), ("serves 4", 4), ("5 months", 5),
            (String(repeating: "9", count: 30) + " hours", 1_000_000_000), (String(repeating: "9", count: 30), 1_000_000_000),
        ]
        for (text, expected) in cases { #expect(G.minutes(text) == expected, "\(text ?? "nil")") }
        #expect(G.totalMinutes(recipe("a", "A", prep: "20")) == 20)
        #expect(G.totalMinutes(recipe("a", "A", cook: "45 min")) == 45)
        #expect(G.totalMinutes(recipe("a", "A", prep: "20", cook: "45 min")) == 65)
        #expect(G.totalMinutes(recipe("a", "A", prep: "about an hour")) == nil)
    }

    @Test func dropsWhatClearlyDoesNotFit() {
        let pasta = recipe("pasta", "Pasta", ingredients: ["spaghetti"], cook: "20 min")
        let thai = recipe("thai", "Pad Thai", ingredients: ["rice noodles", "Peanuts"])
        let steak = recipe("steak", "Steak Frites", ingredients: ["ribeye"])
        let smores = recipe("smores", "S'mores", ingredients: ["graham cracker"])
        let unknown = recipe("mystery", "Mystery Steak", prep: "about an hour")
        let slow = recipe("slow", "Stew", ingredients: ["beans"], cook: "3 hours")
        let all = [pasta, thai, steak, smores, unknown, slow]
        #expect(choose(all, .init(avoid: [" peanut "])).contains(thai) == false)
        #expect(choose(all, .init(maxMinutes: 30)) == [pasta, thai, steak, smores, unknown], "unknown times stay")
        let vegetarian = Set(choose(all, .init(styles: [.vegetarian])).map(\.a))
        #expect(vegetarian == Set([pasta, thai, unknown, slow].map(\.a)), "ham is in graham, and no ingredients means unknown")
        #expect(choose(all, .init(exclude: [pasta.a])).contains(pasta) == false)
    }

    @Test func stylesFirst_andOnlyThemWhenThereAreEnough() {
        let other = recipe("pasta", "Weeknight Pasta", tags: ["easy"])
        func keto(_ count: Int) -> [G.Recipe] { (1...count).map { recipe("k\($0)", "Bowl \($0)", tags: ["keto"]) } }
        #expect(choose([other] + keto(8), .init(styles: [.keto])) == keto(8))
        #expect(choose([other] + keto(7), .init(styles: [.keto])) == keto(7) + [other])
    }

    @Test func surpriseMe_shufflesOnlyOnItsOwn() {
        let many = (0..<30).map { recipe("r\($0)", "Dish \($0)") }
        let first = choose(many, .init(styles: [.surprise], meals: ["dinner"]), seed: 7)
        #expect(first != many && Set(first.map(\.a)) == Set(many.map(\.a)))
        #expect(choose(many, .init(styles: [.surprise], meals: ["dinner"]), seed: 7) == first)
        #expect(choose(many, .init(styles: [.easy, .surprise], meals: ["dinner"]), seed: 7) == many)
    }

    // MARK: Checking the plan (C21)

    private let pasta = recipe("pasta", "Weeknight Pasta")
    private func request(
        days: [String] = ["mon", "tue"], meals: [String] = ["dinner"], taken: [G.Slot]? = nil, _ recipes: [G.Recipe]? = nil
    ) -> G.Request {
        G.Request(
            weekId: "2026-W29", days: days, mealSlots: meals, strategy: G.Strategy.fillEmpty.rawValue,
            candidates: recipes ?? [pasta], occupiedSlots: taken
        )
    }
    private func suggestion(_ day: String = "mon", _ slot: String = "dinner", _ a: String? = nil, _ reason: String? = nil) -> G.Suggestion {
        G.Suggestion(day: day, slot: slot, a: a ?? pasta.a, reason: reason)
    }

    @Test func check_keepsOurTitleAndTidiesTheReason() throws {
        let long = String(repeating: "x", count: 159) + "👩‍🍳"
        let meals = try G.check([suggestion("tue", "dinner", nil, long), suggestion("mon", "dinner", nil, "  leftovers ")], against: request())
        #expect(meals.map(\.id) == ["mon-dinner", "tue-dinner"])
        #expect(meals.map(\.title) == ["Weeknight Pasta", "Weeknight Pasta"])
        #expect(meals.map(\.reason) == ["leftovers", String(repeating: "x", count: 159)])
        #expect(try G.check([suggestion("mon", "dinner", nil, "  ")], against: request()).first?.reason == nil)
    }

    @Test func check_rejectsTheWholePlan() {
        func rejection(_ bad: [G.Suggestion], _ request: G.Request) -> G.Rejection? {
            do { _ = try G.check(bad, against: request); return nil } catch { return error }
        }
        let good = suggestion("tue")
        #expect(rejection([], request()) == .empty)
        #expect(rejection([good, suggestion("monday")], request()) == .unknownDay)
        #expect(rejection([good, suggestion("mon", "dessert")], request()) == .unknownSlot)
        #expect(rejection([good, suggestion("mon", "lunch")], request()) == .unknownSlot)
        #expect(rejection([good, suggestion("wed")], request()) == .unknownSlot)
        #expect(rejection([good, good], request()) == .duplicateSlot)
        #expect(rejection([good, suggestion()], request(taken: [G.Slot("mon", "dinner")])) == .occupied)
        #expect(rejection([good, suggestion("mon", "dinner", address("ghost"))], request()) == .unknownRecipe)
        let ribs = recipe("ribs", "Braised Short Ribs")
        #expect(rejection([suggestion("mon", "breakfast", ribs.a)], request(meals: ["breakfast"], [ribs])) == .unsuitable)
    }

    // MARK: What's typed (C32)

    @Test func numbers() {
        for typed in ["", " ", "0", "00", "abc", "-5", "+5", "4.5", "12 min", String(repeating: "9", count: 30), "9999999999"] {
            #expect(G.number(typed) == nil, "\(typed)")
        }
        #expect(G.number(" 30 ") == 30)
        #expect(G.number("٣٠") == 30)
    }

    @Test func avoidedIngredients() {
        #expect(G.avoided(" olives, mushrooms;;\nblue cheese ,") == ["olives", "mushrooms", "blue cheese"])
        #expect(G.avoided((1...30).map(String.init).joined(separator: ",")).count == 20)
    }

    @Test func capped_countsLikeWebAndNeverCutsACharacter() {
        #expect(G.capped("abc", 3) == "abc")
        #expect(G.capped("ab👩‍🍳c", 4) == "ab")
        #expect(G.capped("é" + String(repeating: "x", count: 10), 5).utf16.count == 5)
    }
}

// MARK: - Recipes from events

private let template = "## Ingredients\n- flour\n\n## Directions\n1. Mix."

private func event(
    _ dTag: String = "pasta", title: String? = "Weeknight Pasta", tags: [String] = ["zapcooking"], extra: [[String]] = [],
    content: String = "", kind: Int = 30023, by pubkey: String = author
) -> NostrEvent {
    NostrEvent(
        id: "id-\(dTag)", pubkey: pubkey, kind: kind, createdAt: 1,
        tags: [["d", dTag]] + (title.map { [["title", $0]] } ?? []) + tags.map { ["t", $0] } + extra, content: content, sig: ""
    )
}

struct MealPlanCandidateTests {
    private func made(_ event: NostrEvent) throws -> MealPlanCandidate { try #require(MealPlanCandidate(event)) }

    /// C15
    @Test func tags_areTheEventsOwn() throws {
        let tags = try made(event(tags: ["ZapCooking", "nostrcooking", "zapcooking-breakfast", "Dinner", "dinner", " "])).recipe.tags
        #expect(tags == ["zapcooking-breakfast", "dinner"])
        #expect(SlotEligibility.fits(title: "Weeknight Pasta", tags: tags, meal: "breakfast"))
        #expect(try made(event(tags: (1...12).map { "tag\($0)" })).recipe.tags.count == 8)
        #expect(try made(event(tags: [String(repeating: "x", count: 100)])).recipe.tags == [String(repeating: "x", count: 80)])
    }

    @Test func title() throws {
        #expect(try made(event(title: "  Spaghetti ")).recipe.title == "Spaghetti")
        #expect(try made(event("weeknight", title: nil)).recipe.title == "weeknight")
        let long = try made(event(title: String(repeating: "T", count: 119) + "🍝🍝")).recipe.title
        #expect(long == String(repeating: "T", count: 119), "120 would cut the emoji")
    }

    @Test func ingredients() throws {
        let tagged = event(extra: [["ingredient", "ignored", "2", "2 lbs chicken"], ["ingredient", "1 cup flour"], ["ingredient"]])
        #expect(try made(tagged).recipe.ingredients == ["chicken", "flour"])
        #expect(try made(event(extra: [["ingredient", "- 1 ½ tbsp Olive oil"], ["ingredient", "12"]])).recipe.ingredients == ["Olive oil", "12"])
        let written = event(content: "## Ingredients\n- 2 lbs chicken\n- flour\n- Flour\n\n## Directions\n1. Mix.")
        #expect(try made(written).recipe.ingredients == ["chicken", "flour"])
        #expect(try made(event(extra: (1...20).map { ["ingredient", "item\($0)"] })).recipe.ingredients.count == 12)
        #expect(try made(event()).recipe.ingredients.isEmpty)
    }

    @Test func times_fromTheTagsFirst() throws {
        let content = "## Details\n- ⏲️ Prep time: 15 min\n- 🍳 Cook time: 30 min\n- 🍽️ Servings: 2\n\n" + template
        let both = try made(event(extra: [["prep_time", "10 min"], ["servings", "4"]], content: content)).recipe
        #expect([both.prepTime, both.cookTime, both.servings] == ["10 min", "30 min", "4"])
        let none = try made(event()).recipe
        #expect([none.prepTime, none.cookTime, none.servings] == [nil, nil, nil])
    }

    /// C16, C17
    @Test func addresses() throws {
        #expect(try made(event("tuscan:stew")).a == address("tuscan:stew"))
        #expect(MealPlanCandidate(event(kind: 1)) == nil)
        #expect(MealPlanCandidate(event("")) == nil)
        #expect(MealPlanCandidate(event("ios-2.3-live-publish-1")) == nil, "hidden")
    }

    @Test func merge_firstOneWins() throws {
        let mine = try made(event("a", title: "Mine")), copy = try made(event("a", title: "Copy")), other = try made(event("b"))
        #expect(MealPlanCandidate.merge([[mine], [copy, other], [other]]).map(\.recipe.title) == ["Mine", "Weeknight Pasta"])
    }
}

// MARK: - Finding recipes

/// Fake relays, device and saved lists around the real reader.
@MainActor
private final class RecipeWorld {
    let time = TestClock()
    let me: Keypair, friend: Keypair
    var reading = FakeRelay.Reading.answers
    var records: [NostrEvent] = []
    var deviceMine: [NostrEvent] = []
    var deviceExplore: [NostrEvent] = []
    var deviceSaved: [NostrEvent] = []
    var lists: [NostrEvent] = []
    var listsAreKnown = true
    var fetched = RecipeBookmarkRepository.ListFetch(events: [], confirmed: false)
    var deleted: Set<String> = []
    var blocked: Set<String> = []
    /// The relay isn't there for these requests only.
    var silentFor: (NostrFilter) -> Bool = { _ in false }
    /// These connect, but never send anything.
    var silentRelays: Set<String> = []
    /// How long the read relays and the saved lists take.
    var slowness: TimeInterval = 0
    private(set) var requests: [[NostrFilter]] = []
    private(set) var relays: Set<String> = []
    private(set) var listFetches = 0
    private var open: [String: Bool] = [:]

    init() {
        me = Self.person(3)
        friend = Self.person(4)
    }

    private static func person(_ seed: UInt8) -> Keypair {
        let key = Data(repeating: seed, count: 32)
        return Keypair(privkey: Hex.encode(key), pubkey: (try? Schnorr.xonlyPubkey(privkey32: key)).map(Hex.encode) ?? "")
    }

    func recipe(_ dTag: String, by person: Keypair? = nil, at time: Int = 100, tags: [String] = ["zapcooking"], content: String = template) async throws -> NostrEvent {
        try await Signer.sign(
            keypair: person ?? friend, kind: 30023, tags: [["d", dTag], ["title", dTag]] + tags.map { ["t", $0] },
            content: content, createdAt: time
        )
    }

    func list(_ recipes: [NostrEvent], by person: Keypair? = nil) async throws -> NostrEvent {
        try await Signer.sign(
            keypair: person ?? me, kind: RecipeBookmarkRepository.listKind,
            tags: [["d", RecipeBookmarkRepository.defaultListDTag]] + recipes.map { ["a", RecipeRepository.coordinate($0)] },
            content: "", createdAt: 50
        )
    }

    func load(_ source: MealPlanGeneration.Source) async throws -> MealPlanRecipes {
        let finder = MealPlanRecipeSource(env: environment)
        let pubkey = me.pubkey
        return try #require(await time.finish { await finder.load(source, pubkey: pubkey) })
    }

    private var environment: MealPlanRecipeSource.Environment {
        MealPlanRecipeSource.Environment(
            reader: RelayReader(transport: transport, clock: time.clock),
            clock: time.clock,
            readRelays: { [self] _ in
                await beSlow()
                return ["wss://mine.example", "wss://pantry.zap.cooking"]
            },
            deviceMine: { [self] _ in deviceMine },
            deviceExplore: { [self] in deviceExplore },
            deviceRecipe: { [self] pubkey, dTag in
                deviceSaved.filter { RecipeRepository.coordinate($0) == "30023:\(pubkey):\(dTag)" }
            },
            savedLists: { [self] _ in .init(lists: lists.map(RecipeBookmarkRepository.toModel), isKnown: listsAreKnown) },
            fetchLists: { [self] _ in
                listFetches += 1
                await beSlow()
                return fetched
            },
            isDeleted: { [self] in deleted.contains($0.id) },
            visible: { [self] events in events.filter { !blocked.contains($0.pubkey) } }
        )
    }

    private func beSlow() async {
        if slowness > 0 { try? await time.sleep(slowness) }
    }

    private var transport: RelayReadTransport {
        RelayReadTransport(
            subscribe: { [self] subId, urls, filters, sink in
                requests.append(filters)
                relays.formUnion(urls)
                let isDown = filters.contains(where: silentFor)
                open[subId] = !isDown
                guard !isDown, case .answers = reading else { return }
                let answering = urls.filter { !silentRelays.contains($0) }
                guard let first = answering.first else { return }
                for event in records where filters.contains(where: { Self.matches(event, $0) }) { sink.onEvent(event, first) }
                for url in answering { sink.onEose(url) }
            },
            connected: { [self] subId in
                if case .down = reading { return [] }
                return open[subId] == true ? relays : []
            },
            unsubscribe: { [self] in open[$0] = nil }
        )
    }

    private static func matches(_ event: NostrEvent, _ filter: NostrFilter) -> Bool {
        filter.kinds?.contains(event.kind) != false && filter.authors?.contains(event.pubkey) != false
            && filter.dTags?.contains(RecipeParser.dTag(event)) != false
            && (filter.tTags.map { tags in event.tags.contains { $0.first == "t" && tags.contains($0[1]) } } ?? true)
    }
}

@MainActor
struct MealPlanRecipeSourceTests {
    private func names(_ found: MealPlanRecipes) -> [String] { found.candidates.map(\.recipe.title) }

    @Test func eachPlace_fromTheDeviceAndRelays() async throws {
        let world = RecipeWorld()
        let mine = try await world.recipe("mine", by: world.me, at: 10), old = try await world.recipe("mine", by: world.me, at: 5)
        let online = try await world.recipe("online", at: 30), saved = try await world.recipe("saved:one", at: 20, tags: [])
        let onDevice = try await world.recipe("device", at: 40)
        world.records = [mine, online, saved]
        world.deviceMine = [old]
        world.deviceExplore = [onDevice]
        world.lists = [try await world.list([onDevice, saved])]
        world.deviceSaved = [onDevice]
        #expect(names(try await world.load(.myRecipes)) == ["mine"])
        #expect(names(try await world.load(.explore)) == ["device", "online", "mine"], "newest first")
        // Without a recipe tag it isn't a recipe, so it can't be planned.
        #expect(names(try await world.load(.saved)) == ["device"])
        let all = try await world.load(.all)
        #expect(names(all) == ["mine", "device", "online"], "each once")
        #expect(all.failed.isEmpty)
    }

    @Test func relays_withoutPantryOrProfileIndexes() async throws {
        let world = RecipeWorld()
        _ = try await world.load(.explore)
        #expect(world.relays.contains("wss://mine.example"))
        #expect(world.relays.isSuperset(of: RelayDefaults.articles))
        #expect(world.relays.isDisjoint(with: ["wss://pantry.zap.cooking", "wss://purplepag.es", "wss://indexer.coracle.social"]))
        #expect(world.requests.first?.first?.limit == 150)
    }

    /// C13
    @Test func noAnswer_isNotNoRecipes() async throws {
        let world = RecipeWorld()
        let saved = try await world.recipe("saved")
        world.lists = [try await world.list([saved])]
        #expect(try await world.load(.explore).failed.isEmpty, "answered: nothing there")
        world.reading = .down
        let found = try await world.load(.all)
        #expect(found.candidates.isEmpty)
        #expect(found.failed == [.myRecipes, .saved, .explore])
        world.reading = .silent
        #expect(try await world.load(.explore).failed == [.explore])
    }

    /// C14
    @Test func oneWithoutAnAnswer_leavesTheRest() async throws {
        let world = RecipeWorld()
        let saved = try await world.recipe("saved")
        world.lists = [try await world.list([saved])]
        world.deviceSaved = [saved]
        world.silentFor = { $0.limit == MealPlanRecipeSource.exploreLimit }
        let found = try await world.load(.all)
        #expect(names(found) == ["saved"])
        #expect(found.failed == [.explore])
    }

    @Test func whatTheDeviceHas_isEnough() async throws {
        let world = RecipeWorld()
        world.reading = .down
        world.deviceExplore = [try await world.recipe("device")]
        let found = try await world.load(.explore)
        #expect(names(found) == ["device"] && found.failed.isEmpty)
    }

    /// C17
    @Test func deletedHiddenAndBlocked_areLeftOut() async throws {
        let world = RecipeWorld()
        let gone = try await world.recipe("gone"), hidden = try await world.recipe("ios-2.3-live-publish-9")
        let old = try await world.recipe("blanked", at: 10), blank = try await world.recipe("blanked", at: 20, content: "[Deleted]")
        let good = try await world.recipe("good"), bad = try await world.recipe("bad", by: world.me)
        world.deleted = [gone.id]
        world.blocked = [world.me.pubkey]
        world.deviceExplore = [gone, hidden, old, good, bad]
        world.records = [blank]
        world.deviceSaved = world.deviceExplore
        world.lists = [try await world.list([gone, hidden, good])]
        #expect(names(try await world.load(.explore)) == ["good"])
        #expect(names(try await world.load(.saved)) == ["good"])
    }

    @Test func aRecipeNobodySigned_isLeftOut() async throws {
        let world = RecipeWorld()
        let real = try await world.recipe("real")
        world.records = [NostrEvent(
            id: real.id, pubkey: real.pubkey, kind: real.kind, createdAt: real.createdAt, tags: real.tags,
            content: real.content + " ", sig: real.sig
        )]
        #expect(try await world.load(.explore).candidates.isEmpty)
    }

    @Test func savedLists_belongToThisAccount_andNotLoadedIsNotEmpty() async throws {
        let world = RecipeWorld()
        let recipe = try await world.recipe("one")
        world.records = [recipe]
        world.lists = [try await world.list([recipe], by: world.friend)]
        #expect(try await world.load(.saved).candidates.isEmpty)

        world.lists = []
        world.listsAreKnown = false
        #expect(try await world.load(.saved).failed == [.saved])
        world.fetched = .init(events: [try await world.list([recipe], by: world.friend)], confirmed: true)
        let others = try await world.load(.saved)
        #expect(others.candidates.isEmpty && others.failed.isEmpty)
        world.fetched = .init(events: [try await world.list([recipe])], confirmed: false)
        #expect(names(try await world.load(.saved)) == ["one"])
        #expect(world.listFetches == 3)
    }

    @Test func saved_asksForAtMost64_eightAtATime() async throws {
        let world = RecipeWorld()
        var recipes: [NostrEvent] = []
        for i in 0..<70 { recipes.append(try await world.recipe("r\(i)")) }
        world.records = recipes
        world.lists = [try await world.list(recipes)]
        let found = try await world.load(.saved)
        #expect(names(found) == (0..<64).map { "r\($0)" })
        #expect(world.requests.map(\.count) == Array(repeating: 8, count: 8))
        #expect(found.failed.isEmpty)
    }

    /// A world with `count` saved recipes that aren't on the device. Only the first
    /// `answering` relays answer; the others connect and stay silent.
    private func slowWorld(_ count: Int, online: Bool = true, answering: Int) async throws -> RecipeWorld {
        let world = RecipeWorld()
        var recipes: [NostrEvent] = []
        for i in 0..<count { recipes.append(try await world.recipe("r\(i)")) }
        world.lists = [try await world.list(recipes)]
        if online { world.records = recipes }
        _ = try await world.load(.explore)
        world.silentRelays = Set(world.relays.sorted().dropFirst(answering))
        return world
    }

    private func timed(_ world: RecipeWorld, _ source: MealPlanGeneration.Source) async throws -> (MealPlanRecipes, TimeInterval) {
        let start = world.time.time
        return (try await world.load(source), world.time.time - start)
    }

    /// Issue #338. It took 64 seconds.
    @Test func mostRelaysSilent_oneLimitForTheWholeLoad() async throws {
        let world = try await slowWorld(64, online: false, answering: 1)
        let (found, seconds) = try await timed(world, .saved)
        #expect(seconds <= MealPlanRecipeSource.wholeWait + 0.2, "\(seconds)")
        #expect(found.candidates.isEmpty)
        #expect(found.failed == [.saved], "not the same as having none")
        let (all, longer) = try await timed(world, .all)
        #expect(longer <= MealPlanRecipeSource.wholeWait + 0.2, "\(longer)")
        #expect(all.failed.contains(.saved))
    }

    /// One group, so it gets its full time and the limit for the whole load plays no part.
    @Test(arguments: [0, 3]) func fewMissing_mostRelaysSilent_isSaid(onDevice: Int) async throws {
        let world = try await slowWorld(8, online: false, answering: 1)
        for i in 0..<onDevice { world.deviceSaved.append(try await world.recipe("r\(i)")) }
        let (found, seconds) = try await timed(world, .saved)
        #expect(seconds < MealPlanRecipeSource.wholeWait - 1, "\(seconds)")
        #expect(names(found) == (0..<onDevice).map { "r\($0)" })
        #expect(found.failed == [.saved], "not the same as having none")
    }

    @Test func outOfTime_keepsWhatArrived() async throws {
        let world = try await slowWorld(64, answering: 6)
        world.silentRelays = [try #require(world.relays.sorted().last)]
        let (found, seconds) = try await timed(world, .saved)
        #expect(seconds <= MealPlanRecipeSource.wholeWait + 0.2, "\(seconds)")
        #expect(names(found).count >= 32 && names(found).count < 64, "\(found.candidates.count)")
        #expect(names(found) == names(found).indices.map { "r\($0)" }, "in the order of the list")
        #expect(found.failed == [.saved])
    }

    @Test func aSlowRelay_withinTheLimit_isNoProblem() async throws {
        let world = try await slowWorld(32, online: false, answering: 1)
        world.silentRelays = [try #require(world.relays.sorted().last)]
        let (found, seconds) = try await timed(world, .saved)
        #expect(seconds > MealPlanRecipeSource.wait && seconds < MealPlanRecipeSource.wholeWait, "\(seconds)")
        #expect(found.candidates.isEmpty && found.failed.isEmpty, "answered: they aren't there")
    }

    @Test func slowLists_leaveTimeForTheRecipes() async throws {
        let world = try await slowWorld(8, answering: 100)
        world.fetched = .init(events: world.lists, confirmed: true)
        world.lists = []
        world.listsAreKnown = false
        world.slowness = 7
        let (found, seconds) = try await timed(world, .saved)
        #expect(names(found).count == 8 && found.failed.isEmpty)
        #expect(seconds < 14, "both at once: \(seconds)")
    }

    @Test func aFullWait_thenTheLimit_stillAsks() async throws {
        let world = try await slowWorld(64, answering: 100)
        world.slowness = 60
        let (found, seconds) = try await timed(world, .saved)
        #expect(names(found).count == 64 && found.failed.isEmpty, "the default relays are enough")
        #expect(seconds <= MealPlanRecipeSource.wholeWait + 0.2, "\(seconds)")
    }

    @Test func within_givesUpOnTime() async throws {
        let time = TestClock()
        let slow: Int?? = await time.finish {
            await time.clock.within(8) { try? await time.sleep(20); return 1 }
        }
        #expect(slow == .some(nil))
        #expect(time.time <= 1009)
        let quick: Int?? = await time.finish { await time.clock.within(8) { 2 } }
        #expect(quick == 2)
    }
}
