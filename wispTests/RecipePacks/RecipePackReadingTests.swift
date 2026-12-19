import Foundation
import Testing
@testable import wisp

/// Spec section 9, reading (R1 to R11). R12 is the planner's own tests.
@MainActor
struct RecipePackReadingTests {

    private func discover(_ world: PackWorld) async throws -> RecipePacksModel {
        let model = world.model(try world.person())
        await world.load(model, .discover)
        return model
    }

    @Test("R1: Discover needs both tags", arguments: [["recipe-pack"], ["zap-cooking"], []])
    func bothTags(topics: [String]) async throws {
        let world = PackWorld(), ann = try world.person()
        world.put(try ann.pack("half", [ann.address("soup")], topics: topics))
        #expect(try await discover(world).screen(.discover) == .none)
        try world.publishPack("whole", by: ann)
        #expect(try await discover(world).screen(.discover).titles == ["whole"])
    }

    @Test("R2: Explore page lists are never packs, in any tab")
    func exploreLists() async throws {
        let world = PackWorld(), org = try world.person()
        world.put(try org.pack("explore-hero", [org.address("soup")]))
        world.put(try org.savedPacks([org.packAddress("explore-hero")]))
        let model = world.model(org)
        for tab in RecipePacksTab.allCases {
            await world.load(model, tab)
            #expect(model.screen(tab) == .none)
        }
        try world.publishPack("explorer", by: org)
        await world.load(model, .discover)
        #expect(model.screen(.discover).titles == ["explorer"])
    }

    @Test("R3: the newest version, then the lowest id")
    func newestVersion() async throws {
        let world = PackWorld(), ann = try world.person()
        world.put(try ann.pack("p", [ann.address("soup")], at: 200, title: "New"), on: [PackWorld.primal])
        world.put(try ann.pack("p", [ann.address("soup")], at: 100, title: "Old"))
        #expect(try await discover(world).screen(.discover).titles == ["New"])

        let a = try ann.pack("p", [ann.address("soup")], at: 300, title: "A")
        let b = try ann.pack("p", [ann.address("soup")], at: 300, title: "B")
        world.put(a, on: [PackWorld.primal])
        world.put(b, on: [PackWorld.nosLol])
        #expect(try await discover(world).screen(.discover).titles == [a.id < b.id ? "A" : "B"])
    }

    @Test("R4: emptying a pack doesn't bring back the older version")
    func emptied() async throws {
        let world = PackWorld(), ann = try world.person()
        world.put(try ann.pack("p", [ann.address("soup")], at: 100))
        world.put(try ann.pack("p", [], at: 200), on: [PackWorld.nosLol])
        #expect(try await discover(world).screen(.discover) == .none)
    }

    @Test("R5: a forged newer version doesn't hide the real one", arguments: [false, true])
    func badSignature(fromDevice: Bool) async throws {
        let world = PackWorld(), ann = try world.person()
        world.put(try ann.pack("p", [ann.address("soup")], at: 100, title: "Real"))
        let newer = try ann.pack("p", [ann.address("soup")], at: 200, title: "Forged")
        let forged = NostrEvent(
            id: newer.id, pubkey: newer.pubkey, kind: newer.kind, createdAt: newer.createdAt,
            tags: newer.tags, content: "changed", sig: newer.sig
        )
        if fromDevice { world.stored = [forged] } else { world.put(forged) }
        #expect(try await discover(world).screen(.discover).titles == ["Real"])
        #expect(!world.kept.contains { $0.content == "changed" })
    }

    @Test("R6 and R8: IDs are used exactly as written", arguments: [
        "pasta:-weeknight", "https://example.com/r/1", "trailing space ", " leading", "a/b(c)",
    ])
    func exactIDs(id: String) async throws {
        let world = PackWorld(), ann = try world.person(), me = try world.person()
        world.put(try ann.recipe(id))
        // The trimmed ID is a different recipe.
        if id != id.trimmingCharacters(in: .whitespaces) {
            world.put(try ann.recipe(id.trimmingCharacters(in: .whitespaces)))
        }
        world.put(try ann.pack("p", ["30023:\(ann.pubkey.uppercased()):\(id)"]))
        let model = world.model(me)
        await world.load(model, .discover)
        guard case .packs(let packs, _) = model.screen(.discover) else { Issue.record("no pack"); return }
        #expect(model.recipeCount(packs[0]) == 1)

        let repository = RecipeRepository(relays: [])
        let detail = world.detail(ann.packAddress("p"), pack: packs[0].event, repository: repository)
        await world.load(detail)
        let address = try #require(detail.shownRecipes.first)
        #expect(detail.recipeState(address) == .loaded)
        // Opening it uses the route on its card.
        let recipe = try #require(detail.recipe(address))
        let route = RecipeRoute(author: recipe.pubkey, dTag: RecipeParser.dTag(recipe))
        #expect(route.dTag == id)
        #expect(await repository.requestRecipe(author: route.author, dTag: route.dTag)?.id == recipe.id)
    }

    @Test("R7: one rule for the card, the pack screen and the grid")
    func whatCounts() async throws {
        let world = PackWorld(), ann = try world.person(), bob = try world.person(), me = try world.person()
        for id in ["soup", "pie", "hidden"] { world.put(try ann.recipe(id)) }
        world.put(try bob.recipe("stew"))
        world.muted = [bob.pubkey]
        world.reported = [ann.address("hidden")]
        let pack = try ann.pack("p", [
            ann.address("soup"), ann.address("soup"), ann.address("hidden"), bob.address("stew"),
            "30024:\(ann.pubkey):draft", "30023:nothex:x", "30023:\(ann.pubkey): ", "junk",
            ann.address("ios-2.3-live-publish-1"), ann.address("pie"),
        ])
        world.put(pack)
        let model = world.model(me)
        await world.load(model, .discover)
        #expect(RecipePacksText.recipeCount(model.recipeCount(try #require(RecipePack(pack)))) == "2 recipes")
        let detail = world.detail(ann.packAddress("p"), pack: pack)
        await world.load(detail)
        #expect(detail.shownRecipes.map(\.dTag) == ["soup", "pie"])
        #expect(detail.count(.loaded) == 2)
        #expect(detail.count(.notFound) == 0)
        #expect(detail.count(.failed) == 0)
    }

    @Test("A pack with no recipes left to show isn't listed")
    func nothingLeft() async throws {
        let world = PackWorld(), ann = try world.person(), bob = try world.person()
        world.put(try ann.pack("p", [bob.address("stew")]))
        world.muted = [bob.pubkey]
        let model = try await discover(world)
        #expect(model.screen(.discover) == .none)
        world.muted = []
        #expect(model.screen(.discover).titles == ["p"])
    }

    @Test("R9: a saved pack whose ID contains a colon")
    func savedPackWithColon() async throws {
        let world = PackWorld(), ann = try world.person(), me = try world.person()
        try world.publishPack("pack:one", by: ann)
        world.put(try me.savedPacks([ann.packAddress("pack:one")]))
        let model = world.model(me)
        await world.load(model, .saved)
        #expect(model.screen(.saved).titles == ["pack:one"])
        #expect(model.screen(.saved).notices.isEmpty)
    }

    @Test("R10: pantry is never contacted")
    func noPantry() async throws {
        let world = PackWorld(), ann = try world.person(), me = try world.person()
        world.add("wss://mine.example")
        let mine: [String] = [PackWorld.pantry, "wss://Pantry.zap.cooking/", "wss://mine.example"]
        world.writeRelays = [me.pubkey: .found(mine), ann.pubkey: .found([PackWorld.pantry])]
        world.put(try me.savedPacks([ann.packAddress("lost")]))
        let model = world.model(me)
        for tab in RecipePacksTab.allCases { await world.load(model, tab) }
        await world.load(world.detail(ann.packAddress("lost")))
        #expect(world.requests.contains { $0.relays.contains("wss://mine.example") })
        #expect(!world.requests.contains { $0.relays.contains { $0.lowercased().contains("pantry") } })
    }

    @Test("R11: a big pack is split, and every recipe is asked for once")
    func bigPack() async throws {
        let world = PackWorld()
        let people = try (0..<25).map { _ in try world.person() }
        let addresses = (0..<60).map { people[$0 % 25].address("recipe \($0)") }
        let pack = try people[0].pack("big", addresses)
        await world.load(world.detail(people[0].packAddress("big"), pack: pack))
        let recipeRequests = world.requests.filter { $0.filters.contains { $0.kinds == [RecipeParser.recipeKind] } }
        #expect(recipeRequests.count == 3)
        #expect(recipeRequests.allSatisfy { $0.filters.count <= 10 })
        let asked = recipeRequests.flatMap(\.filters).flatMap { filter in
            (filter.dTags ?? []).map { "30023:\(filter.authors![0]):\($0)" }
        }
        #expect(asked.sorted() == addresses.sorted())
    }

    @Test("One author's long list is split too")
    func longList() {
        let author = String(repeating: "a", count: 64)
        let addresses = (0..<1_020).map { RecipeAddress(kind: 30023, author: author, dTag: "\($0)") }
        let requests = RecipePackLoader.requests(for: addresses)
        #expect(requests.count == 3)
        #expect(requests.flatMap(\.filters).allSatisfy { $0.dTags!.count <= 50 })
        #expect(requests.flatMap(\.addresses) == addresses)
    }

    @Test("Recipes that weren't asked for are ignored")
    func unaskedRecipes() async throws {
        let world = PackWorld(), ann = try world.person()
        world.ignoresFilters = true
        world.put(try ann.recipe("soup"))
        world.put(try ann.recipe("other"))
        let repository = RecipeRepository(relays: [])
        let detail = world.detail(
            ann.packAddress("p"), pack: try ann.pack("p", [ann.address("soup")]), repository: repository
        )
        await world.load(detail)
        #expect(detail.count(.loaded) == 1)
        #expect(repository.cached(author: ann.pubkey, dTag: "other") == nil)
    }

    @Test("Reads the pack relays the spec lists, and nothing else")
    func packRelays() {
        #expect(Set(RecipePackLoader.relays.own) == Set(RelayDefaults.defaults + RelayDefaults.articles))
        #expect(RecipePackLoader.relays.own.contains(RecipePackLoader.mainRelay))
    }

    @Test("The title falls back to the ID")
    func title() throws {
        let ann = try PackWorld().person()
        #expect(RecipePack(try ann.pack("my-id", [ann.address("soup")], title: "  "))?.title == "my-id")
        #expect(RecipePack(try ann.pack("my-id", [ann.address("soup")], title: " Mine "))?.title == "Mine")
        #expect(RecipePack(try ann.pack("  ", [ann.address("soup")])) == nil)
    }
}
