import Foundation
import Testing
@testable import wisp

/// Loading grocery lists: L1 to L16 of the iOS grocery spec.
@MainActor
struct GroceryLoadingTests {

    private typealias G = Groceries
    private let id = GroceryWorld.id, one = GroceryWorld.one, two = GroceryWorld.two, three = GroceryWorld.three

    @Test("L1: no relay answers")
    func noAnswer() async throws {
        let world = GroceryWorld([FakeRelay(one, .down), FakeRelay(two, .silent)])
        for url in RelayDefaults.defaults { world.relays[url]?.reading = .down }
        let store = world.store(try world.account())
        #expect(store.tab == .loading)
        await world.time.finish { await store.load() }
        #expect(store.tab == .notLoaded)
        #expect(!store.isLoading)
    }

    @Test("L2: enough relays finish with nothing")
    func nothing() async throws {
        let world = GroceryWorld()
        #expect(await world.loaded(try world.account()).tab == .empty)
    }

    @Test("L3: the relays that refuse these records don't count")
    func onlyRefusingRelays() async throws {
        let world = GroceryWorld([
            FakeRelay("wss://purplepag.es", .answers), FakeRelay("wss://nostr.wine", .answers),
            FakeRelay(one, .silent), FakeRelay(two, .silent),
        ])
        #expect(await world.loaded(try world.account()).tab == .notLoaded)
    }

    @Test("L4: a list older than 600 other records, from relays that send 100 at a time")
    func olderThanManyOthers() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        let others = try await world.others(600, by: me) { 1000 + $0 }
        for relay in world.own {
            world.caps[relay.url] = 100
            relay.records += others
        }
        let store = await world.loaded(me)
        #expect(store.lists.map(\.rows) == [["Milk"]])
        #expect(store.tab == .lists(incomplete: false))
    }

    @Test("L5: more records in one second than a page holds")
    func oneFullSecond() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        try await world.save(G.list(G.item("Rice"), id: "new"), at: 900, by: me)
        let others = try await world.others(150, by: me) { _ in 500 }
        for relay in world.own {
            world.caps[relay.url] = 100
            relay.records += others
        }
        let store = await world.loaded(me)
        #expect(store.lists.map(\.rows) == [["Rice"], ["Milk"]])
        #expect(store.tab == .lists(incomplete: false))
    }

    @Test("A relay that ignores the date asked for ends after 100 pages, and isn't complete")
    func aRelayThatIgnoresUntil() async throws {
        let relay = FakeRelay(one, .answers)
        let world = GroceryWorld([relay]), me = try world.account()
        world.ignoresUntil = true
        relay.records = try await world.others(3, by: me) { _ in 500 }
        let store = await world.loaded(me)
        #expect(store.tab == .notLoaded)
        #expect(relay.readCount == GroceryRelayReader.Paging.pages)
    }

    /// `perPage`: on one page, or a few on each.
    @Test("A relay that sends many changed copies isn't read to the end", arguments: [(30, 500), (50, 500), (60, 20)])
    func manyChangedCopies(count: Int, perPage: Int) async throws {
        let relay = FakeRelay(one, .answers)
        let world = GroceryWorld([relay]), me = try world.account()
        let real = try await world.save(G.list(G.item("Milk")), at: 100, by: me, on: [])
        relay.records = world.changedCopies(of: real, count, from: 1000)
        world.caps[one] = perPage
        #expect(await world.loaded(me).tab == (count < 50 ? .empty : .notLoaded))
    }

    @Test("The same for events nobody asked for", arguments: [30, 50])
    func manyEventsNobodyAskedFor(count: Int) async throws {
        let world = GroceryWorld([FakeRelay(one, .answers)]), me = try world.account(), other = try world.account()
        world.alsoSends[one] = try await world.others(count, by: other) { 1000 + $0 }
        #expect(await world.loaded(me).tab == (count < 50 ? .empty : .notLoaded))
    }

    @Test("A list it sent before that still shows")
    func listBeforeManyChangedCopies() async throws {
        let world = GroceryWorld([FakeRelay(one, .answers)]), me = try world.account()
        let real = try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        world.alsoSends[one] = world.changedCopies(of: real, 50, from: 1000)
        let store = await world.loaded(me)
        #expect(store.lists.map(\.rows) == [["Milk"]])
        #expect(store.tab == .lists(incomplete: true))
    }

    @Test("L6: one relay sends a list and stalls")
    func stalls() async throws {
        let world = GroceryWorld([FakeRelay(one, .stalls), FakeRelay(two, .silent), FakeRelay(three, .silent)])
        let me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me, on: [one])
        let store = await world.loaded(me)
        #expect(store.lists.map(\.rows) == [["Milk"]])
        #expect(store.tab == .lists(incomplete: true))
    }

    @Test("L7: a refresh with no answers keeps the lists")
    func failedRefresh() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        let store = await world.loaded(me)
        for relay in world.relays.values { relay.reading = .down }
        await world.time.finish { await store.load() }
        #expect(store.lists.map(\.rows) == [["Milk"]])
        #expect(store.tab == .lists(incomplete: true))
    }

    @Test("L8: a locked newest version never gives way to an older one")
    func lockedNewest() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        try await world.saveRaw(#"{"items":"milk"}"#, at: 200, by: me)
        let store = await world.loaded(me)
        #expect(store.lists.isEmpty)
        #expect(store.lockedLists == [GroceryLockedList(id: id, date: 200)])
        #expect(store.tab == .lists(incomplete: false))
        #expect(!store.rename(id, to: "New"))
        store.delete(id)
        await world.time.run(30)
        #expect(world.published.isEmpty)
    }

    @Test("L8: a list on screen is locked when a newer version turns out to be")
    func becomesLocked() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        let store = await world.loaded(me)
        try await world.saveRaw("[]", at: 200, by: me)
        await world.time.finish { await store.load() }
        #expect(store.lists.isEmpty)
        #expect(store.lockedLists.map(\.date) == [200])
    }

    @Test("L9: opening, refreshing and waiting never signs or sends anything")
    func loadingSavesNothing() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        try await world.saveRaw(#"{"items":[{"id":"1","name":"A"},7],"title":" "}"#, id: "odd", at: 100, by: me)
        try await world.saveRaw("junk", id: "locked", at: 100, by: me)
        try await world.save(G.list(id: "gone"), at: 100, by: me)
        try await world.delete("gone", at: 100, by: me)
        let store = await world.loaded(me)
        #expect(Set(store.lists.map(\.id)) == [id, "odd"])
        await world.time.finish { await store.load() }
        await world.time.finish { await store.resume() }
        await world.time.finish { await store.flush() }
        await world.time.run(60)
        #expect(world.published.isEmpty)
        #expect(world.count(.encrypt) + world.count(.sign) + world.count(.signDeletion) == 0)
    }

    @Test("L10: with no connection, the copy on the device opens and can be edited")
    func offline() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        _ = await world.loaded(me)
        for relay in world.relays.values { relay.reading = .down }
        let store = await world.loaded(me)
        #expect(store.tab == .lists(incomplete: true))
        #expect(store.setChecked("Milk", in: id, to: true))
        #expect(store.list(id)?.rows == ["Milk ✓"])
    }

    @Test("L11: a deletion only one relay has hides the list. A later version shows")
    func deletedOnOneRelay() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        try await world.delete(at: 100, by: me, on: [two])
        #expect(await world.loaded(me).tab == .empty)
        try await world.save(G.list(G.item("Rice")), at: 101, by: me, on: [one])
        #expect(await world.loaded(me).lists.map(\.rows) == [["Rice"]])
    }

    @Test("Someone else's deletion doesn't count")
    func deletionBySomeoneElse() async throws {
        let world = GroceryWorld(), me = try world.account(), other = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        let tags = Nip09.deletionTagsForAddressable(kind: GroceryEvents.kind, pubkey: me.pubkey, dTag: "grocery-" + id)
        world.put(try await GroceryCrypto.signer.sign(other, Nip09.kindDeletion, tags, "", 500))
        #expect(await world.loaded(me).lists.count == 1)
    }

    @Test("L12: after a refusal the signer isn't asked for the rest, until Try again")
    func signerRefuses() async throws {
        let world = GroceryWorld(), me = try world.account()
        world.isRemote = true
        for n in 1...5 { try await world.save(G.list(id: "\(n)"), at: 100 + n, by: me) }
        world.signerRefuses = true
        let store = await world.loaded(me)
        #expect(world.count(.decrypt) == 1)
        #expect(store.lockedLists.map(\.id) == ["5", "4", "3", "2", "1"])
        await world.time.finish { await store.load() }
        #expect(world.count(.decrypt) == 1)

        world.signerRefuses = false
        await world.time.finish { await store.retryLoad("2") }
        #expect(store.lists.count == 5)
        #expect(store.lockedLists.isEmpty)
        #expect(world.count(.decrypt) == 6)
        await world.time.finish { await store.load() }
        #expect(world.count(.decrypt) == 6)
    }

    /// The changed copy has the real one's id and signature, and comes before or after it.
    @Test("L13: a newer version with a bad signature is ignored", arguments: [true, false])
    func badSignature(comesFirst: Bool) async throws {
        let world = GroceryWorld(), me = try world.account()
        let good = try await world.save(G.list(G.item("Milk")), at: 100, by: me, on: [comesFirst ? two : one])
        world.put(NostrEvent(id: good.id, pubkey: good.pubkey, kind: good.kind, createdAt: 200, tags: good.tags,
                             content: good.content, sig: good.sig), on: [comesFirst ? one : two])
        let store = await world.loaded(me)
        #expect(store.lists.map(\.updatedAt) == [100])
        #expect(world.copies[me.pubkey]?.records[id]?.createdAt == 100)
    }

    @Test("L14: pantry is never asked, or sent anything")
    func pantry() async throws {
        let pantry = FakeRelay("wss://pantry.zap.cooking", .answers)
        let world = GroceryWorld([pantry, FakeRelay(one, .answers)]), me = try world.account()
        let store = await world.loaded(me)
        store.create(title: "Party")
        await world.time.run(until: { !store.hasUnsaved })
        store.delete(try #require(store.lists.first).id)
        await world.time.run(until: { !store.hasUnsaved })
        #expect(world.published.count == 2)
        #expect(world.asked.contains(one))
        #expect(!world.asked.contains { $0.contains("pantry") })
    }

    @Test("L15: a list that's only missing from relays stays")
    func missing() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        let store = await world.loaded(me)
        for relay in world.own { relay.records = [] }
        await world.time.finish { await store.load() }
        #expect(store.lists.count == 1)
        #expect(await world.loaded(me).lists.count == 1)
    }

    @Test("L16: a deletion is remembered when the relay that has it is gone")
    func rememberedDeletion() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me, on: [one])
        try await world.delete(at: 100, by: me, on: [two])
        #expect(await world.loaded(me).lists.isEmpty)
        world.relays[two]?.reading = .down
        #expect(await world.loaded(me).lists.isEmpty)
    }

    @Test("Only grocery records are unlocked")
    func onlyGroceryRecords() async throws {
        let world = GroceryWorld(), me = try world.account()
        let tags = [["d", "mealplan-2026-W50"]]
        world.put(try await GroceryCrypto.signer.sign(me, GroceryEvents.kind, tags, "x", 100))
        #expect(await world.loaded(me).tab == .empty)
        #expect(world.count(.decrypt) == 0)
    }

    @Test("The device copy stays encrypted, is per account, and goes with the account")
    func deviceCopy() async throws {
        let name = "grocery-device-copy-test"
        let defaults = try #require(UserDefaults(suiteName: name))
        defaults.removePersistentDomain(forName: name)
        defer { defaults.removePersistentDomain(forName: name) }
        let world = GroceryWorld(), me = try world.account(), other = try world.account()
        var copy = GroceryDeviceCopy()
        copy.keep(try await world.save(G.list(G.item("Milk")), at: 200, by: me))
        copy.keep(try await world.save(G.list(G.item("Old")), at: 100, by: me))
        copy.keep(try await world.save(G.list(id: "gone"), at: 100, by: me))
        copy.delete("gone", at: 100)
        copy.keep(try await world.save(G.list(id: "gone"), at: 100, by: me))
        copy.save(me.pubkey, defaults: defaults)

        let loaded = GroceryDeviceCopy.load(me.pubkey, defaults: defaults)
        #expect(loaded.records.mapValues(\.createdAt) == [id: 200])
        #expect(loaded.records[id]?.hasValidSignature() == true)
        #expect(loaded.deletedAt == ["gone": 100])
        #expect(GroceryDeviceCopy.load(other.pubkey, defaults: defaults).records.isEmpty)
        let stored = defaults.stringArray(forKey: GroceryDeviceCopy.recordsKey(me.pubkey)) ?? []
        #expect(stored.count == 1 && !stored.joined().contains("Milk"))
        AccountDeletion.sweepDefaults(pubkey: me.pubkey, defaults: defaults)
        let after = GroceryDeviceCopy.load(me.pubkey, defaults: defaults)
        #expect(after.records.isEmpty && after.deletedAt.isEmpty)
    }
}
