import Foundation
import Testing
@testable import wisp

/// Saving grocery lists: S1 to S27 of the iOS grocery spec.
@MainActor
struct GrocerySavingTests {

    private typealias G = Groceries
    private let id = GroceryWorld.id, one = GroceryWorld.one, two = GroceryWorld.two, three = GroceryWorld.three

    /// A saved list, loaded.
    private func start(_ world: GroceryWorld, _ me: Keypair, _ items: GroceryItem...) async throws -> GroceryStore {
        try await world.save(GroceryList(id: id, title: "Party", items: items, now: 1), at: 100, by: me)
        return await world.loaded(me)
    }

    private func settle(_ world: GroceryWorld, _ store: GroceryStore) async {
        await world.time.run(until: { !store.hasUnsaved })
    }

    private func last(_ world: GroceryWorld, _ me: Keypair) async throws -> GroceryList {
        try #require(try await world.list(world.saves.last, me))
    }

    @Test("S1: keeps what another device added, with only the two tags")
    func addedElsewhere() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        try await world.save(G.list(G.item("Milk"), G.item("Bread")), at: 200, by: me)
        #expect(store.setChecked("Milk", in: id, to: true))
        await settle(world, store)
        #expect(world.saves.count == 1)
        #expect(world.saves.first?.tags == [["d", "grocery-party"], ["client", "Zap Cooking"]])
        #expect(try await last(world, me).rows == ["Milk ✓", "Bread"])
        #expect(store.list(id)?.rows == ["Milk ✓", "Bread"])
        #expect(store.notices.isEmpty && store.saving.isEmpty)
    }

    @Test("S2: an amount changed here, a category there")
    func amountAndCategory() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk", "1"))
        try await world.save(G.list(G.item("Milk", "1").setting(["category": .string("dairy")])), at: 200, by: me)
        store.editItem("Milk", in: id, name: "Milk", quantity: "2", category: "other")
        await settle(world, store)
        let item = try #require(try await last(world, me).items.first)
        #expect(item.quantity == "2" && item.category == "dairy" && item.json["origin"] == .string("manual"))
    }

    @Test("S3 and S4: nothing is signed when relays can't be checked, and Try again saves once")
    func notChecked() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        for relay in world.own { relay.reading = .down }
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(60)
        #expect(world.count(.encrypt) + world.count(.sign) == 0)
        #expect(world.published.isEmpty)
        #expect(store.notices[id]?.why == .unconfirmed && store.isUnsaved(id))
        #expect(store.list(id)?.rows == ["Milk ✓"])

        for relay in world.own { relay.reading = .answers }
        store.retrySave(id)
        await settle(world, store)
        #expect(world.saves.count == 1)
        #expect(store.notices.isEmpty)
    }

    /// The list is on this phone, and nowhere else but on the relay that sends the changed copy.
    @Test("A changed copy and no real one: too little is known to save or delete")
    func changedCopyOnly() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        let real = try #require(world.own[0].records.first)
        world.own[0].records = world.changedCopies(of: real, 1, from: 200)
        world.own[1].records = []
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(60)
        #expect(store.notices[id]?.why == .unconfirmed && store.isUnsaved(id))
        store.delete(id)
        await world.time.run(60)
        #expect(store.deleteStopped?.why == .unchecked)
        #expect(world.count(.sign) + world.count(.signDeletion) == 0)
        #expect(world.published.isEmpty)

        // With the real one next to it, it doesn't matter.
        world.own[1].records = [real]
        store.retrySave(id)
        await settle(world, store)
        #expect(try await last(world, me).rows == ["Milk ✓"])
        #expect(store.notices.isEmpty)
    }

    @Test("S5: edited offline from the device copy, then saved on top of web's change")
    func editedOffline() async throws {
        let world = GroceryWorld(), me = try world.account()
        _ = try await start(world, me, G.item("Milk"))
        for relay in world.relays.values { relay.reading = .down }
        let store = await world.loaded(me)
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(30)
        try await world.save(G.list(G.item("Milk"), G.item("Bread")), at: 200, by: me)
        for relay in world.relays.values { relay.reading = .answers }
        await world.time.finish { await store.resume() }
        await settle(world, store)
        #expect(try await last(world, me).rows == ["Milk ✓", "Bread"])
        #expect(world.saves.count == 1)
    }

    @Test("S6: the newest version is locked")
    func newestLocked() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        try await world.saveRaw("junk", at: 200, by: me)
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(60)
        #expect(world.published.isEmpty)
        #expect(store.notices[id]?.why == .locked)
        #expect(store.list(id)?.rows == ["Milk ✓"])
    }

    @Test("S7 and S16: edited here after being deleted, also when one relay still has the list")
    func deletedElsewhere() async throws {
        for keepsList in [false, true] {
            let world = GroceryWorld(), me = try world.account()
            let store = try await start(world, me, G.item("Milk"))
            world.relays[one]?.records = []
            if !keepsList { world.relays[two]?.records = [] }
            try await world.delete(at: 100, by: me, on: [one])
            store.setChecked("Milk", in: id, to: true)
            await world.time.run(60)
            #expect(world.published.isEmpty)
            #expect(store.notices[id]?.why == .deleted)
            await world.time.finish { await store.load() }
            await world.time.run(60)
            #expect(world.published.isEmpty)
            #expect(store.list(id)?.rows == ["Milk ✓"])
        }
    }

    @Test("S8: every relay rejects it, or one of three accepts")
    func rejected() async throws {
        for accepting in [0, 1] {
            let world = GroceryWorld([FakeRelay(one, .answers), FakeRelay(two, .answers), FakeRelay(three, .answers)])
            let me = try world.account()
            let store = try await start(world, me, G.item("Milk"))
            for relay in world.own.dropFirst(accepting) { relay.saving = .rejects }
            store.setChecked("Milk", in: id, to: true)
            await world.time.run(60)
            #expect(world.saves.count == 1)
            #expect(store.hasUnsaved == (accepting == 0))
            #expect(store.notices[id]?.why == (accepting == 0 ? .unconfirmed : nil))
        }
    }

    @Test("S9: a relay kept the save without saying so")
    func keptSilently() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        for relay in world.own { relay.saving = .keepsButNeverAnswers }
        store.add([G.item("Eggs")], to: id)
        await world.time.run(60)
        #expect(store.notices[id]?.why == .unconfirmed)
        for relay in world.own { relay.saving = .accepts }
        store.retrySave(id)
        await settle(world, store)
        #expect(world.saves.count == 1)
        #expect(store.list(id)?.rows == ["Milk", "Eggs"])
        #expect(store.notices.isEmpty)
    }

    @Test("An item added in a save that looked failed can be removed again")
    func removedAfterAFailedSave() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        for relay in world.own { relay.saving = .keepsButNeverAnswers }
        store.add([G.item("Eggs")], to: id)
        await world.time.run(60)
        for relay in world.own { relay.saving = .accepts }
        store.removeItems(["Eggs"], from: id)
        await settle(world, store)
        #expect(try await last(world, me).rows == ["Milk"])
        #expect(store.notices.isEmpty)
    }

    @Test("S10: an edit during a save stays, and is saved next")
    func editDuringASave() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"), G.item("Eggs"))
        world.before = { step in
            if step == .publish, world.count(.publish) == 1 { store.setChecked("Eggs", in: self.id, to: true) }
        }
        store.setChecked("Milk", in: id, to: true)
        await settle(world, store)
        let saved = try await [world.list(world.saves.first, me), world.list(world.saves.last, me)]
        #expect(world.saves.count == 2)
        #expect(saved.map { $0?.rows } == [["Milk ✓", "Eggs"], ["Milk ✓", "Eggs ✓"]])
        #expect(store.list(id)?.rows == ["Milk ✓", "Eggs ✓"])
    }

    @Test("S11: dated later than both dates of the version it replaces")
    func datedLater() async throws {
        let world = GroceryWorld(), me = try world.account(), ahead = world.now + 1000
        try await world.saveRaw(#"{"items":[{"id":"a","name":"A"}],"updatedAt":\#(ahead + 500)}"#, at: ahead, by: me)
        let store = await world.loaded(me)
        store.setChecked("a", in: id, to: true)
        await settle(world, store)
        #expect(world.saves.first?.createdAt == ahead + 501)
    }

    @Test("S12: an item removed here comes back, named, when web changed its amount")
    func keptItem() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"), G.item("Onions", "1"))
        try await world.save(G.list(G.item("Milk"), G.item("Onions", "2")), at: 200, by: me)
        store.removeItems(["Onions"], from: id)
        #expect(store.list(id)?.rows == ["Milk"])
        await settle(world, store)
        #expect(store.list(id)?.rows == ["Milk", "Onions 2"])
        #expect(store.notices[id] == GroceryNotice(kept: ["Onions"]))
        #expect(!store.isUnsaved(id))
        store.dismissKept(id)
        #expect(store.notices.isEmpty)
        #expect(world.published.isEmpty)
    }

    @Test("S14: a new list with 12 items is one save")
    func newList() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = await world.loaded(me)
        let recipe = "30023:p:a:b"
        let new = try #require(store.create(title: "Week", recipeLinks: [recipe], items: (1...12).map { G.item("\($0)") }))
        #expect(store.list(new)?.items.count == 12)
        await settle(world, store)
        #expect(world.saves.count == 1)
        let saved = try await last(world, me)
        #expect(saved.items.count == 12 && saved.recipeLinks == [recipe] && saved.title == "Week")
        #expect(world.saves.first?.createdAt == world.now)
    }

    @Test("A new list that couldn't be saved stays, and is saved once")
    func newListOffline() async throws {
        let world = GroceryWorld(), me = try world.account()
        for relay in world.relays.values { relay.reading = .down }
        let store = await world.loaded(me)
        let new = try #require(store.create(title: "Week", items: [G.item("Milk")]))
        await world.time.run(60)
        #expect(store.isUnsaved(new))
        for relay in world.relays.values { relay.reading = .answers }
        await world.time.finish { await store.load() }
        await settle(world, store)
        #expect(store.lists.map(\.rows) == [["Milk"]])
        #expect(world.own.allSatisfy { $0.records.count == 1 })
        #expect(store.notices.isEmpty)
    }

    @Test("S15: missing from every relay, with no deletion")
    func missing() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        for relay in world.own { relay.records = [] }
        store.setChecked("Milk", in: id, to: true)
        await settle(world, store)
        #expect(try await last(world, me).rows == ["Milk ✓"])
    }

    @Test("S17: a version dated after the deletion isn't deleted")
    func newerThanTheDeletion() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        try await world.delete(at: 150, by: me)
        try await world.save(G.list(G.item("Milk"), G.item("Bread")), at: 151, by: me)
        store.setChecked("Milk", in: id, to: true)
        await settle(world, store)
        #expect(try await last(world, me).rows == ["Milk ✓", "Bread"])
    }

    @Test("S18: Keep this list saves all of it, dated after the deletion")
    func keepDeleted() async throws {
        let world = GroceryWorld(), me = try world.account(), ahead = world.now + 500
        let store = try await start(world, me, G.item("Milk"), G.item("Eggs"))
        try await world.delete(at: ahead, by: me)
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(30)
        #expect(store.notices[id]?.why == .deleted)
        store.keepDeleted(id)
        await settle(world, store)
        #expect(world.saves.count == 1)
        #expect(world.saves.first?.createdAt == ahead + 1)
        #expect(try await last(world, me).rows == ["Milk ✓", "Eggs"])
        await world.time.finish { await store.load() }
        #expect(store.lists.count == 1 && store.notices.isEmpty)
    }

    @Test("S19: Keep this list, and a newer version has turned up")
    func keepDeletedWithNewer() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        try await world.delete(at: 150, by: me)
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(30)
        try await world.save(G.list(G.item("Milk"), G.item("Bread")), at: 200, by: me)
        store.keepDeleted(id)
        await settle(world, store)
        #expect(try await last(world, me).rows == ["Milk ✓", "Bread"])
    }

    @Test("S18: Keep this list also saves when the deleted version was a locked one")
    func keepDeletedAfterLocked() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"), G.item("Eggs"))
        try await world.saveRaw("junk", at: 200, by: me)
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(30)
        #expect(store.notices[id]?.why == .locked)
        // One relay missed the deletion and still has the locked version.
        try await world.delete(at: 300, by: me, on: [one])
        world.relays[one]?.records.removeAll { $0.kind == GroceryEvents.kind }
        await world.time.finish { await store.load() }
        await world.time.run(30)
        #expect(store.notices[id]?.why == .deleted)
        #expect(world.published.isEmpty)
        store.keepDeleted(id)
        await settle(world, store)
        #expect(world.saves.count == 1)
        #expect((world.saves.first?.createdAt ?? 0) > 300)
        #expect(try await last(world, me).rows == ["Milk ✓", "Eggs"])
        await world.time.finish { await store.load() }
        #expect(store.lists.count == 1 && store.notices.isEmpty && !store.hasUnsaved)
    }

    @Test("S20: Remove it takes the list off this phone and publishes nothing")
    func removeDeleted() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        try await world.delete(at: 150, by: me)
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(30)
        await world.time.finish { await store.removeDeleted(self.id) }
        #expect(store.lists.isEmpty && store.notices.isEmpty && !store.hasUnsaved)
        #expect(world.copies[me.pubkey]?.records.isEmpty == true)
        await world.time.run(60)
        #expect(world.count(.encrypt) + world.count(.sign) + world.count(.signDeletion) == 0)
        #expect(world.published.isEmpty)
    }

    @Test("S21: a newer version arrives while the signer is asking")
    func changedWhileSigning() async throws {
        let world = GroceryWorld(), me = try world.account()
        world.isRemote = true
        let store = try await start(world, me, G.item("Milk"))
        let newer = try await GroceryEvents.make(
            G.list(G.item("Milk"), G.item("Bread")).setting(["updatedAt": .int(200)]), keypair: me
        )
        var askedAgain = false
        world.before = { step in
            guard step == .sign else { return }
            if world.count(.sign) == 1 { world.put(newer) } else { askedAgain = store.notices[self.id]?.signingAgain == true }
        }
        store.setChecked("Milk", in: id, to: true)
        await settle(world, store)
        #expect(world.count(.sign) == 2)
        #expect(askedAgain)
        #expect(world.saves.count == 1)
        #expect(try await last(world, me).rows == ["Milk ✓", "Bread"])
        #expect(store.notices.isEmpty)
    }

    @Test("S22: it changes a second time")
    func changedTwice() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        var newer: [NostrEvent] = []
        for (date, name) in [(200, "Bread"), (300, "Rice")] {
            let list = G.list(G.item("Milk"), G.item(name)).setting(["updatedAt": .int(Int64(date))])
            newer.append(try await GroceryEvents.make(list, keypair: me))
        }
        world.before = { step in
            if step == .sign, !newer.isEmpty { world.put(newer.removeFirst()) }
        }
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(60)
        #expect(world.published.isEmpty)
        #expect(world.count(.sign) == 2)
        #expect(store.notices[id] == GroceryNotice(why: .changed))
        store.retrySave(id)
        await settle(world, store)
        #expect(try await last(world, me).rows == ["Milk ✓", "Rice"])
    }

    @Test("S23: a connected relay that never answers stops a save once")
    func silentRelay() async throws {
        let world = GroceryWorld([FakeRelay(one, .answers), FakeRelay(two, .answers), FakeRelay(three, .silent)])
        let me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(60)
        #expect(world.published.isEmpty)
        #expect(store.notices[id]?.why == .unconfirmed)
        store.retrySave(id)
        await settle(world, store)
        #expect(world.saves.count == 1)
        store.setChecked("Milk", in: id, to: false)
        await settle(world, store)
        #expect(world.saves.count == 2)
    }

    @Test("S24: once a relay accepts, nothing is checked again")
    func acceptedThenSilent() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        var requests = 0
        world.before = { step in
            guard step == .publish else { return }
            for relay in world.relays.values { relay.reading = .silent }
            requests = world.requestCount
        }
        store.setChecked("Milk", in: id, to: true)
        await settle(world, store)
        await world.time.run(60)
        #expect(store.notices.isEmpty)
        #expect(requests > 0 && world.requestCount == requests)
    }

    @Test("S25: a load finds that the save that looked failed had arrived")
    func aLoadFindsTheSave() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"))
        for relay in world.own { relay.saving = .keepsButNeverAnswers }
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(60)
        #expect(store.isUnsaved(id))
        await world.time.finish { await store.load() }
        #expect(store.notices.isEmpty && !store.hasUnsaved)
        await world.time.run(60)
        #expect(world.saves.count == 1)
    }

    @Test("S26: a load finds the change before the save starts")
    func aLoadFindsTheChange() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("Milk"), G.item("Onions", "1"))
        try await world.save(G.list(G.item("Milk"), G.item("Onions", "2")), at: 200, by: me)
        store.removeItems(["Onions"], from: id)
        await world.time.finish { await store.load() }
        #expect(world.count(.sign) == 0)
        #expect(store.notices[id] == GroceryNotice(kept: ["Onions"]))
    }

    @Test("S27: after the signer refuses, a refresh doesn't ask it again")
    func signerRefuses() async throws {
        let world = GroceryWorld(), me = try world.account()
        world.isRemote = true
        let store = try await start(world, me, G.item("Milk"))
        world.signerRefuses = true
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(30)
        #expect(store.notices[id]?.why == .refused)
        let asked = world.steps.count
        await world.time.finish { await store.load() }
        await world.time.finish { await store.flush() }
        // Also when the cook comes back from the signer app.
        await world.time.finish { await store.resume() }
        await world.time.run(60)
        #expect(world.steps.count == asked)
        world.signerRefuses = false
        store.retrySave(id)
        await settle(world, store)
        #expect(world.saves.count == 1)
    }

    /// `edits`: the cook changes something else instead of tapping Try again.
    @Test("S27: a locked version found after that, and one that opens, change nothing about it", arguments: [false, true])
    func signerRefusesThenLocked(edits: Bool) async throws {
        let world = GroceryWorld(), me = try world.account()
        world.isRemote = true
        let store = try await start(world, me, G.item("Milk"))
        world.signerRefuses = true
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(30)
        #expect(store.notices[id]?.why == .refused)
        let asked = world.count(.encrypt)
        world.signerRefuses = false

        try await world.saveRaw("junk", at: 200, by: me)
        await world.time.finish { await store.load() }
        await world.time.run(30)
        #expect(store.notices[id]?.why == .locked)
        try await world.save(G.list(G.item("Milk"), G.item("Bread")), at: 300, by: me)
        await world.time.finish { await store.load() }
        await world.time.finish { await store.resume() }
        await world.time.run(30)
        #expect(world.count(.encrypt) == asked && world.published.isEmpty)
        #expect(store.notices[id]?.why == .refused, "the changes are still not saved, and it says so")
        #expect(store.list(id)?.rows == ["Milk ✓", "Bread"])

        if edits { store.add([G.item("Rice")], to: id) } else { store.retrySave(id) }
        await settle(world, store)
        #expect(try await last(world, me).rows == ["Milk ✓", "Bread"] + (edits ? ["Rice"] : []))
        #expect(store.notices.isEmpty)
    }

    @Test("S27: after another edit, a save that only missed the relays is tried again by itself")
    func editAfterRefusal() async throws {
        let world = GroceryWorld(), me = try world.account()
        world.isRemote = true
        let store = try await start(world, me, G.item("Milk"))
        world.signerRefuses = true
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(30)
        #expect(store.notices[id]?.why == .refused)
        world.signerRefuses = false
        for relay in world.own { relay.reading = .down }
        store.add([G.item("Rice")], to: id)
        await world.time.run(60)
        #expect(store.notices[id]?.why == .unconfirmed && world.published.isEmpty)
        for relay in world.own { relay.reading = .answers }
        await world.time.finish { await store.load() }
        await settle(world, store)
        #expect(try await last(world, me).rows == ["Milk ✓", "Rice"])
    }

    @Test("S27: a signer that didn't unlock a newer version isn't asked again when the cook comes back")
    func signerRefusesToUnlock() async throws {
        let world = GroceryWorld(), me = try world.account()
        world.isRemote = true
        let store = try await start(world, me, G.item("Milk"))
        try await world.save(G.list(G.item("Milk"), G.item("Bread")), at: 200, by: me)
        world.signerRefuses = true
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(30)
        #expect(store.notices[id]?.why == .locked)
        let asked = world.steps.count
        await world.time.finish { await store.resume() }
        await world.time.run(60)
        #expect(world.steps.count == asked)
        world.signerRefuses = false
        store.retrySave(id)
        await settle(world, store)
        #expect(try await last(world, me).rows == ["Milk ✓", "Bread"])
    }

    @Test("A change to how é is written is an edit too")
    func normalization() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me, G.item("cafe\u{301}"))
        store.rename(id, to: "Cafe\u{301}")
        await settle(world, store)
        store.rename(id, to: "Caf\u{E9}")
        await settle(world, store)
        #expect(world.saves.count == 2)
        #expect(Array(try await last(world, me).title.unicodeScalars).count == 4)
    }

    @Test("F4: an unreadable item is still there, unchanged, after an edit")
    func unreadableItem() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.saveRaw(#"{"items":[{"id":"1","name":"A"},{"id":"2","name":5,"x":1.5},{"id":"3","name":"C"}]}"#, at: 100, by: me)
        let store = await world.loaded(me)
        #expect(store.list(id)?.unreadableItemCount == 1)
        store.removeItems(["1", "2"], from: id)
        await settle(world, store)
        let saved = try await last(world, me)
        #expect(saved.rawItems.first == .object(["id": .string("2"), "name": .int(5), "x": .double(1.5)]))
        #expect(saved.rows == ["C"])
    }
}
