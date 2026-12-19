import Foundation
import Testing
@testable import wisp

/// Spec section 9, states (T1 to T18).
@MainActor
struct RecipePackStateTests {

    private let net = PackWorld.nostrNet

    @Test("T1: no relay answers", arguments: RecipePacksTab.allCases, [FakeRelay.Reading.down, .silent, .refuses])
    func noAnswer(tab: RecipePacksTab, reading: FakeRelay.Reading) async throws {
        let world = PackWorld(reading), model = world.model(try world.person())
        await world.load(model, tab)
        #expect(model.screen(tab) == .failed)
    }

    @Test("T2: every relay finishes with nothing", arguments: RecipePacksTab.allCases)
    func nothing(tab: RecipePacksTab) async throws {
        let world = PackWorld(), model = world.model(try world.person())
        #expect(model.screen(tab) == .loading)
        await world.load(model, tab)
        #expect(model.screen(tab) == .none)
    }

    @Test("T3: one relay sends a pack and stalls")
    func partial() async throws {
        let world = PackWorld(.silent), ann = try world.person()
        world.set(.stalls, on: [PackWorld.nosLol])
        try world.publishPack("p", by: ann)
        let model = world.model(ann)
        await world.load(model, .discover)
        #expect(model.screen(.discover).titles == ["p"])
        #expect(model.screen(.discover).notices == [.mayBeMissing])
    }

    @Test("T4: one relay's nothing isn't proof")
    func oneEmptyAnswer() async throws {
        let world = PackWorld(.down), model = world.model(try world.person())
        world.set(.answers, on: [PackWorld.nosLol])
        await world.load(model, .discover)
        #expect(model.screen(.discover) == .failed)
    }

    @Test("T5: a failed refresh keeps the packs", arguments: RecipePacksTab.allCases)
    func failedRefresh(tab: RecipePacksTab) async throws {
        let world = PackWorld(), me = try world.person()
        try world.publishPack("p", by: me)
        world.put(try me.savedPacks([me.packAddress("p")]))
        let model = world.model(me)
        await world.load(model, tab)
        #expect(model.screen(tab).notices.isEmpty)
        world.set(.down)
        await world.load(model, tab)
        #expect(model.screen(tab).titles == ["p"])
        #expect(model.screen(tab).notices.contains(.mayBeMissing))
    }

    @Test("T6: stored packs, no connection", arguments: RecipePacksTab.allCases)
    func offline(tab: RecipePacksTab) async throws {
        let world = PackWorld(.down), me = try world.person()
        world.stored = [try me.pack("p", [me.address("soup")]), try me.savedPacks([me.packAddress("p")])]
        let model = world.model(me)
        model.open(tab)
        await world.time.run(0.1)
        #expect(model.screen(tab) == .packs([RecipePack(world.stored[0])!], notices: []), "at once")
        await world.load(model, tab)
        #expect(model.screen(tab).titles == ["p"])
        #expect(model.screen(tab).notices.contains(.mayBeMissing))
    }

    @Test("T7: a saved pack that's gone and one that couldn't load get separate lines")
    func savedMix() async throws {
        let world = PackWorld(), me = try world.person(), ann = try world.person(), bob = try world.person()
        try world.publishPack("here", by: ann)
        world.writeRelays[bob.pubkey] = .failed
        world.put(try me.savedPacks([ann.packAddress("here"), ann.packAddress("gone"), bob.packAddress("unknown")]))
        let model = world.model(me)
        await world.load(model, .saved)
        #expect(model.screen(.saved).titles == ["here"])
        #expect(model.screen(.saved).notices == [.savedNotLoaded(1), .savedNotFound(1)])
        // A muted author's missing pack isn't mentioned.
        world.muted = [bob.pubkey]
        #expect(model.screen(.saved).notices == [.savedNotFound(1)])
    }

    @Test("Saved packs, none of which loaded, aren't “no saved packs”")
    func noSavedPackLoads() async throws {
        let world = PackWorld(), me = try world.person(), ann = try world.person()
        world.put(try me.savedPacks([ann.packAddress("a"), ann.packAddress("b")]))
        let model = world.model(me)
        await world.load(model, .saved)
        #expect(model.screen(.saved) == .onlyNotices([.savedNotFound(2)]))
    }

    @Test("T8: the saved list couldn't be read")
    func savedListUnread() async throws {
        let world = PackWorld(), me = try world.person()
        world.add("wss://mine.example", .silent)
        world.writeRelays[me.pubkey] = .found(["wss://mine.example"])
        let model = world.model(me)
        await world.load(model, .saved)
        #expect(model.screen(.saved) == .failed)
    }

    @Test("T9: the cook's relays couldn't be looked up", arguments: [RecipePacksTab.mine, .saved])
    func lookupFails(tab: RecipePacksTab) async throws {
        let world = PackWorld(), me = try world.person()
        world.writeRelays[me.pubkey] = .failed
        let model = world.model(me)
        await world.load(model, tab)
        #expect(model.screen(tab) == .failed)
        // What the pack relays have still shows.
        try world.publishPack("p", by: me)
        world.put(try me.savedPacks([me.packAddress("p")]))
        await world.load(model, tab)
        #expect(model.screen(tab).titles == ["p"])
        #expect(model.screen(tab).notices.contains(.mayBeMissing))
    }

    @Test("T10: Try again works", arguments: RecipePacksTab.allCases)
    func retry(tab: RecipePacksTab) async throws {
        let world = PackWorld(.down), me = try world.person()
        try world.publishPack("p", by: me)
        world.put(try me.savedPacks([me.packAddress("p")]))
        let model = world.model(me)
        await world.load(model, tab)
        #expect(model.screen(tab) == .failed)
        world.set(.answers)
        await world.load(model, tab)
        #expect(model.screen(tab).titles == ["p"])
        #expect(model.screen(tab).notices.isEmpty)
    }

    @Test("T11 and T12: a recipe that's gone and one that couldn't load, and Try again")
    func mixedRecipes() async throws {
        let world = PackWorld(), ann = try world.person()
        for id in ["1", "2", "3", "5"] { world.put(try ann.recipe(id)) }
        world.put(try ann.blank("2"))
        // Two relays saying nothing about 4 aren't enough. nostr.wine doesn't count for
        // that, but it does for 2, which it has.
        world.set(.silent, on: [PackWorld.nosLol, "wss://eden.nostr.land", "wss://relay.noswhere.com"])
        let detail = world.detail(
            ann.packAddress("p"), pack: try ann.pack("p", (1...5).map { ann.address("\($0)") })
        )
        await world.load(detail)
        #expect(detail.shownRecipes.filter { detail.recipe($0) != nil }.map(\.dTag) == ["1", "3", "5"])
        #expect(RecipePacksText.recipesNotFound(detail.count(.notFound)) == "1 recipe couldn't be found.")
        #expect(RecipePacksText.recipesNotLoaded(detail.count(.failed)) == "Couldn't load 1 recipe")

        world.set(.answers)
        world.put(try ann.recipe("4"))
        world.clearRequests()
        detail.retryRecipes()
        await world.settle(detail)
        #expect(world.filters.flatMap { $0.dTags ?? [] } == ["4"])
        #expect(detail.count(.loaded) == 4)
        #expect(detail.count(.failed) == 0)
        #expect(detail.count(.notFound) == 1)
    }

    @Test("T13: a pack no relay has, then one no relay answered for")
    func noPack() async throws {
        let world = PackWorld(), ann = try world.person()
        let gone = world.detail(ann.packAddress("gone"))
        #expect(gone.state == .loading)
        await world.load(gone)
        #expect(gone.state == .notFound)

        world.set(.down)
        let unknown = world.detail(ann.packAddress("unknown"))
        await world.load(unknown)
        #expect(unknown.state == .failed)

        world.set(.answers)
        try world.publishPack("unknown", by: ann)
        unknown.retryPack()
        await world.settle(unknown)
        #expect(unknown.state == .shown)
        #expect(unknown.pack?.title == "unknown")
    }

    @Test("T14: a pack opened from its card, with no connection")
    func offlinePack() async throws {
        let world = PackWorld(.down), ann = try world.person()
        world.stored = [try ann.recipe("kept")]
        let repository = RecipeRepository(relays: [])
        repository.ingest([try ann.recipe("in feed")])
        let pack = try ann.pack("p", ["kept", "in feed", "lost"].map(ann.address), title: "Dinners")
        let detail = world.detail(ann.packAddress("p"), pack: pack, repository: repository)
        #expect(detail.pack?.title == "Dinners")
        detail.open()
        await world.time.run(0.1)
        #expect(detail.count(.loaded) == 2, "before any relay answers")
        await world.settle(detail)
        #expect(detail.state == .shown)
        #expect(detail.count(.loaded) == 2)
        #expect(detail.count(.failed) == 1)
    }

    @Test("T15: recipes only on relay.nostr.net load and open, and the Recipes feed doesn't change")
    func onlyOnTheMainRelay() async throws {
        let world = PackWorld(), ann = try world.person()
        for id in ["a", "b"] { world.put(try ann.recipe(id, at: 10), on: [net]) }
        let repository = RecipeRepository(relays: [])
        repository.ingest([try ann.recipe("feed", at: 5000)])
        let pack = try ann.pack("p", ["a", "b"].map(ann.address))
        var detail: RecipePackDetailModel? = world.detail(ann.packAddress("p"), pack: pack, repository: repository)
        await world.load(detail!)
        #expect(detail?.count(.loaded) == 2)
        #expect(await repository.requestRecipe(author: ann.pubkey, dTag: "a") != nil)
        #expect(repository.recipes.map(RecipeParser.dTag) == ["feed"])
        #expect(repository.oldestHeldCreatedAt == 5000)
        #expect(!world.kept.contains { $0.kind == RecipeParser.recipeKind }, "would join the feed at the next start")
        detail = nil
        #expect(await repository.requestRecipe(author: ann.pubkey, dTag: "a") == nil, "gone with its screen")
    }

    @Test("T16: when a tab asks again")
    func askingAgain() async throws {
        let world = PackWorld(), model = world.model(try world.person())
        model.open(.discover)
        await world.time.run(until: { model.screen(.discover) == .none })
        world.clearRequests()
        await world.time.run(5)
        model.open(.discover)
        await world.time.run(1)
        #expect(world.requests.isEmpty)
        await world.load(model, .discover)
        #expect(world.requests.count == 1, "pull to refresh")
        await world.time.run(16)
        model.open(.discover)
        await world.time.run(1)
        #expect(world.requests.count == 2)
        await world.time.run(30)

        for reading in [FakeRelay.Reading.down, .answers] {
            // Everything answers but the main relay: complete, but not proof of nothing.
            world.set(reading)
            world.set(.down, on: [net])
            await world.load(model, .discover)
            #expect(model.screen(.discover) == .failed)
            world.clearRequests()
            model.open(.discover)
            await world.time.run(0.1)
            #expect(world.requests.count == 1, "a failed tab asks every time")
            await world.time.run(30)
        }
    }

    @Test("T17: nothing is missing while relay.nostr.net is down")
    func mainRelayDown() async throws {
        let world = PackWorld(), me = try world.person(), ann = try world.person()
        world.set(.down, on: [net])
        // The cook's own relays have the list.
        world.add("wss://mine.example")
        world.writeRelays[me.pubkey] = .found(["wss://mine.example"])
        world.put(try me.savedPacks([ann.packAddress("p")]))
        let model = world.model(me)
        await world.load(model, .discover)
        #expect(model.screen(.discover) == .failed)
        await world.load(model, .saved)
        #expect(model.screen(.saved) == .onlyNotices([.savedNotLoaded(1)]))
        #expect(RecipePacksNotice.savedNotLoaded(1).canRetry)

        let pack = world.detail(ann.packAddress("p"))
        await world.load(pack)
        #expect(pack.state == .failed)
        let withRecipe = world.detail(ann.packAddress("q"), pack: try ann.pack("q", [ann.address("soup")]))
        await world.load(withRecipe)
        #expect(withRecipe.count(.failed) == 1)
        #expect(withRecipe.count(.notFound) == 0)
    }

    @Test("A slow relay.nostr.net is waited for")
    func mainRelaySlow() async throws {
        let world = PackWorld(), ann = try world.person()
        world.set(.answersAfter(8), on: [net])
        try world.publishPack("p", by: ann, on: [net])
        let model = world.model(ann)
        await world.load(model, .discover)
        #expect(model.screen(.discover).titles == ["p"])
    }

    @Test("T18: the pack's author's relays decide too", arguments: ["silent", "lookup fails", "answers", "has it"])
    func authorsRelays(theirs: String) async throws {
        let world = PackWorld(), me = try world.person(), ann = try world.person()
        world.add("wss://ann.example", theirs == "silent" ? .silent : .answers)
        world.writeRelays[ann.pubkey] = theirs == "lookup fails" ? .failed : .found(["wss://ann.example"])
        if theirs == "has it" { try world.publishPack("p", by: ann, on: ["wss://ann.example"]) }
        world.put(try me.savedPacks([ann.packAddress("p")]))
        let model = world.model(me), detail = world.detail(ann.packAddress("p"))
        await world.load(model, .saved)
        await world.load(detail)
        switch theirs {
        case "has it":
            #expect(model.screen(.saved).titles == ["p"])
            #expect(detail.state == .shown)
        case "answers":
            #expect(model.screen(.saved) == .onlyNotices([.savedNotFound(1)]))
            #expect(detail.state == .notFound)
        default:
            #expect(model.screen(.saved) == .onlyNotices([.savedNotLoaded(1)]))
            #expect(detail.state == .failed)
        }
    }

    @Test("Recipes show as they arrive, and all settle within 15 seconds")
    func recipesSettle() async throws {
        let world = PackWorld(.silent), ann = try world.person()
        world.set(.answersAfter(2), on: [PackWorld.primal])
        world.put(try ann.recipe("a"), on: [PackWorld.primal])
        let detail = world.detail(ann.packAddress("p"), pack: try ann.pack("p", ["a", "b"].map(ann.address)))
        detail.open()
        await world.time.run(3)
        #expect(detail.count(.loaded) == 1)
        #expect(detail.count(.loading) == 1)
        await world.time.run(12)
        #expect(detail.count(.loading) == 0)
        #expect(detail.count(.failed) == 1)
    }

    @Test("A newer version replaces the card's, and its new recipes load")
    func newerVersion() async throws {
        let world = PackWorld(), ann = try world.person()
        for id in ["a", "b"] { world.put(try ann.recipe(id)) }
        world.put(try ann.pack("p", ["b", "a"].map(ann.address), at: 2000, title: "New"))
        let detail = world.detail(
            ann.packAddress("p"), pack: try ann.pack("p", [ann.address("a")], at: 1000, title: "Old")
        )
        #expect(detail.pack?.title == "Old")
        await world.load(detail)
        #expect(detail.pack?.title == "New")
        #expect(detail.shownRecipes.map(\.dTag) == ["b", "a"])
        #expect(detail.count(.loaded) == 2)
        #expect(world.filters.filter { $0.dTags?.contains("a") == true }.count == 1, "asked for once")
    }

    @Test("Singular and plural")
    func wording() {
        #expect(RecipePacksText.notice(.savedNotLoaded(2)) == "2 saved packs couldn't be loaded.")
        #expect(RecipePacksText.notice(.savedNotLoaded(1)) == "1 saved pack couldn't be loaded.")
        #expect(RecipePacksText.notice(.savedNotFound(1)) == "1 saved pack couldn't be found.")
        #expect(RecipePacksText.recipesNotLoaded(2) == "Couldn't load 2 recipes")
        #expect(RecipePacksText.recipesNotLoaded(1) == "Couldn't load 1 recipe")
        #expect(RecipePacksText.recipesNotFound(1) == "1 recipe couldn't be found.")
    }
}
