import Foundation
import Testing
@testable import wisp

/// Spec section 9, other people's content (C1 to C5) and accounts (A1 to A7).
@MainActor
struct RecipePackPeopleTests {

    /// One pack by Ann, in Discover and saved by the reader.
    private func annsPack(_ world: PackWorld) throws -> (ann: PackWorld.Person, me: PackWorld.Person, pack: NostrEvent) {
        let ann = try world.person(), me = try world.person()
        let pack = try world.publishPack("p", by: ann)
        world.put(try me.savedPacks([ann.packAddress("p")]))
        return (ann, me, pack)
    }

    @Test("C1: muting a pack's author hides it at once, and unmuting brings it back")
    func mute() async throws {
        let world = PackWorld(), (ann, me, pack) = try annsPack(world), model = world.model(me)
        await world.load(model, .discover)
        await world.load(model, .saved)
        let detail = world.detail(ann.packAddress("p"), pack: pack)
        #expect(!detail.isHidden)
        world.muted = [ann.pubkey]
        #expect(model.screen(.discover) == .none)
        #expect(model.screen(.saved) == .none)
        #expect(detail.isHidden, "C4: its screen closes")
        world.muted = []
        #expect(model.screen(.discover).titles == ["p"])
        #expect(model.screen(.saved).titles == ["p"])
    }

    @Test("A reported author's packs are hidden, but the reader's own never are")
    func reportedAuthor() async throws {
        let world = PackWorld(), (ann, me, _) = try annsPack(world), model = world.model(me)
        await world.load(model, .discover)
        world.reportedAuthors = [ann.pubkey]
        #expect(model.screen(.discover) == .none)
        let mine = world.model(ann)
        world.put(try ann.pack("q", [me.address("stew")]))
        await world.load(mine, .mine)
        #expect(mine.screen(.mine).titles == ["q"], "p's only recipe is by the reported author")
    }

    @Test("C2: a reported pack stays hidden after its author changes it")
    func report() async throws {
        let world = PackWorld(), (ann, me, pack) = try annsPack(world), model = world.model(me)
        let target = ReportTarget.event(pack)
        #expect(target.coordinate == ann.packAddress("p"))
        #expect(target.eventId == pack.id)
        await world.load(model, .discover)
        world.reported = [try #require(target.coordinate)]
        #expect(model.screen(.discover) == .none)
        world.put(try ann.pack("p", [ann.address("soup"), ann.address("pie")], at: 5000))
        await world.load(model, .discover)
        #expect(model.screen(.discover) == .none)
        // A restart is a new model that reads the same stored report.
        let again = world.model(me)
        await world.load(again, .discover)
        #expect(again.screen(.discover) == .none)
        world.reported = []
        #expect(again.screen(.discover).titles == ["p"])
    }

    @Test("C2 and C3: a pack is only hidden once a relay took the report", .serialized, arguments: [true, false])
    func reportIsSent(accepted: Bool) async throws {
        let world = PackWorld(), ann = try world.person(), me = try world.person()
        let pack = try ann.pack("p", [ann.address("soup")])
        let reports = ReportedContent.shared, before = reports.activePubkey
        reports.bind(activePubkey: me.pubkey)
        defer {
            for key in [ReportedContent.eventIdsKey, ReportedContent.coordinatesKey, ReportedContent.pubkeysKey] {
                UserDefaults.standard.removeObject(forKey: key(me.pubkey))
            }
            if let before { reports.bind(activePubkey: before) } else { reports.unbind() }
        }
        let outcome = await ReportSender.submit(
            target: .event(pack), category: .spam, reason: "",
            keypair: Keypair(privkey: Hex.encode(me.key), pubkey: me.pubkey), relays: ["wss://test.invalid"],
            publish: { _, urls in accepted ? urls : [] }
        )
        #expect(outcome == (accepted ? .sent : .failed))
        // The app was restarted.
        reports.bind(activePubkey: me.pubkey)
        let address = RecipeAddress(ann.packAddress("p"), kind: RecipeAddress.packKind)!
        #expect(PackVisibility.live.isHidden(address) == accepted)
    }

    @Test("C5: no Report or Mute User on your own pack")
    func ownPack() throws {
        let world = PackWorld(), ann = try world.person(), me = try world.person()
        let pack = try #require(RecipePack(try ann.pack("p", [ann.address("soup")])))
        #expect(PackSafetyActions.isOffered(pack, to: me.pubkey))
        #expect(!PackSafetyActions.isOffered(pack, to: ann.pubkey))
    }

    // MARK: - Accounts

    private func accounts(_ world: PackWorld) throws -> (a: PackWorld.Person, b: PackWorld.Person) {
        let a = try world.person(), b = try world.person()
        try world.publishPack("a's", by: a)
        world.put(try a.savedPacks([a.packAddress("a's")]))
        return (a, b)
    }

    private func current(_ session: RecipePacksSession, _ person: PackWorld.Person) throws -> RecipePacksModel {
        session.accountChanged(to: person.pubkey)
        let model = try #require(session.model)
        #expect(model.pubkey == person.pubkey)
        #expect(model.tab == .discover)
        return model
    }

    @Test("A1, A3 and A6: switching accounts, on and off line", arguments: [true, false])
    func switching(online: Bool) async throws {
        let world = PackWorld(), (a, b) = try accounts(world)
        let session = RecipePacksSession(env: world.environment)
        let first = try current(session, a)
        first.tab = .saved
        for tab in [RecipePacksTab.mine, .saved] {
            await world.load(first, tab)
            #expect(first.screen(tab).titles == ["a's"])
        }
        // What A loaded is on the device now.
        world.stored = world.kept
        if !online { world.set(.down) }

        let second = try current(session, b)
        for tab in [RecipePacksTab.mine, .saved] {
            second.open(tab)
            for _ in 0..<200 {
                #expect(second.screen(tab).titles.isEmpty)
                await world.time.run(0.1)
            }
            #expect(second.screen(tab) == (online ? .none : .failed))
        }
        let back = try current(session, a)
        #expect(back !== first)
        for tab in [RecipePacksTab.mine, .saved] {
            await world.load(back, tab)
            #expect(back.screen(tab).titles == ["a's"])
        }
    }

    @Test("A2: switching while something loads", arguments: [
        (RecipePacksTab.mine, 1.0), (.saved, 1.0), (.saved, 5.0), (.discover, 1.0),
    ])
    func switchingWhileLoading(tab: RecipePacksTab, after: TimeInterval) async throws {
        let world = PackWorld(), (a, b) = try accounts(world)
        world.set(.answersAfter(3))
        let session = RecipePacksSession(env: world.environment)
        let first = try current(session, a)
        first.open(tab)
        await world.time.run(after)
        let second = try current(session, b)
        second.open(.mine)
        second.open(.saved)
        await world.time.run(40)
        #expect(first.screen(tab).titles.isEmpty, "nothing that arrived after the switch was used")
        #expect(second.screen(.mine) == .none)
        #expect(second.screen(.saved) == .none)
    }

    @Test("A4: relays that answer with someone else's pack or list")
    func wrongAuthor() async throws {
        let world = PackWorld(), (_, b) = try accounts(world)
        world.ignoresFilters = true
        let model = world.model(b)
        for tab in [RecipePacksTab.mine, .saved] {
            await world.load(model, tab)
            #expect(model.screen(tab) == .none)
        }
        world.set(.down)
        world.stored = world.relays[PackWorld.primal]!.records
        let offline = world.model(b)
        await world.load(offline, .mine)
        #expect(offline.screen(.mine) == .failed)
    }

    @Test("A5: what's hidden belongs to the account")
    func hiddenPerAccount() async throws {
        let world = PackWorld(), (ann, me, _) = try annsPack(world), other = try world.person()
        let session = RecipePacksSession(env: world.environment)
        world.muted = [ann.pubkey]
        let first = try current(session, me)
        await world.load(first, .discover)
        #expect(first.screen(.discover) == .none)
        world.muted = []
        let second = try current(session, other)
        await world.load(second, .discover)
        #expect(second.screen(.discover).titles == ["p"])
    }

    @Test("A7: a watch-only account only needs its public key")
    func watchOnly() async throws {
        let world = PackWorld(), (a, _) = try accounts(world)
        let model = RecipePacksModel(pubkey: a.pubkey, env: world.environment)
        for tab in RecipePacksTab.allCases {
            await world.load(model, tab)
            #expect(model.screen(tab).titles == ["a's"])
        }
    }

    @Test("The flag is off")
    func flag() { #expect(!FeatureFlags.recipePacksEnabled) }

    @Test("A recipe its author deletes leaves an open pack")
    func deletedRecipe() async throws {
        let world = PackWorld(), ann = try world.person()
        let recipe = try ann.recipe("soup")
        world.put(recipe)
        let repository = RecipeRepository(relays: [])
        let pack = try ann.pack("p", [ann.address("soup")])
        let detail = world.detail(ann.packAddress("p"), pack: pack, repository: repository)
        await world.load(detail)
        #expect(detail.count(.loaded) == 1)
        repository.removeRecipe(coordinate: ann.address("soup"), asOf: recipe.createdAt)
        #expect(detail.count(.loaded) == 0)
        // A relay that hasn't heard yet doesn't bring it back.
        let again = world.detail(ann.packAddress("p"), pack: pack, repository: repository)
        await world.load(again)
        #expect(again.count(.notFound) == 1)
    }
}
