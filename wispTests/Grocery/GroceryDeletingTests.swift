import Foundation
import Testing
@testable import wisp

/// Deleting grocery lists, and switching accounts: D1 to D10, A1 to A6 and U1 of the iOS
/// grocery spec.
@MainActor
struct GroceryDeletingTests {

    private typealias G = Groceries
    private let id = GroceryWorld.id, one = GroceryWorld.one, two = GroceryWorld.two

    private func start(_ world: GroceryWorld, _ me: Keypair, at date: Int = 100) async throws -> GroceryStore {
        try await world.save(G.list(G.item("Milk")), at: date, by: me)
        return await world.loaded(me)
    }

    private func delete(_ world: GroceryWorld, _ store: GroceryStore) async {
        store.delete(id)
        await world.time.run(until: { store.deleting.isEmpty })
    }

    @Test("D1: no relay accepts the delete")
    func notAccepted() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me)
        for relay in world.own { relay.saving = .rejects }
        await delete(world, store)
        #expect(store.lists.count == 1)
        #expect(store.deleteStopped == GroceryDeleteStopped(listId: id, title: "Party", why: .unconfirmed))
        #expect(world.copies[me.pubkey]?.records[id] != nil)
        store.dismissDeleteStopped()
        #expect(store.deleteStopped == nil)
    }

    @Test("D2: dated as the version on screen, with Android's tags")
    func dated() async throws {
        let world = GroceryWorld(), me = try world.account(), ahead = world.now + 1000
        let store = try await start(world, me, at: ahead)
        let event = try #require(world.own.first?.records.first)
        await delete(world, store)
        #expect(world.deletions.map(\.createdAt) == [ahead])
        #expect(world.deletions.first?.tags == [["a", "30078:\(me.pubkey):grocery-party"], ["k", "30078"], ["e", event.id]])
        #expect(world.saves.isEmpty)
        #expect(store.lists.isEmpty && store.deleteStopped == nil && store.tab == .empty)
        #expect(world.copies[me.pubkey]?.records.isEmpty == true)
        // The relays here keep the list, as one that missed the deletion would.
        await world.time.finish { await store.load() }
        #expect(store.lists.isEmpty)
    }

    @Test("D3 and D4: changed on another device, so it's shown first, and deleted the second time")
    func changedElsewhere() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me)
        try await world.save(G.list(G.item("Milk"), G.item("Bread"), title: "Big party"), at: 200, by: me)
        await delete(world, store)
        #expect(world.published.isEmpty && world.count(.signDeletion) == 0)
        #expect(store.list(id)?.rows == ["Milk", "Bread"])
        #expect(store.deleteStopped == GroceryDeleteStopped(listId: id, title: "Big party", why: .changed))
        await delete(world, store)
        #expect(world.deletions.map(\.createdAt) == [200])
        #expect(store.lists.isEmpty && store.deleteStopped == nil)
    }

    @Test("D5: the same, with an unsaved edit here")
    func changedElsewhereWithAnEdit() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me)
        try await world.save(G.list(G.item("Milk"), G.item("Bread")), at: 200, by: me)
        store.setChecked("Milk", in: id, to: true)
        await delete(world, store)
        #expect(store.deleteStopped?.why == .changed)
        #expect(store.list(id)?.rows == ["Milk ✓", "Bread"])
        await world.time.run(until: { !store.hasUnsaved })
        #expect(world.deletions.isEmpty)
        #expect(try await world.list(world.saves.last, me)?.rows == ["Milk ✓", "Bread"])
    }

    @Test("D6: a locked newer version, too few relays, or a signer that refuses", arguments: [
        GroceryNotDeleted.locked, .unchecked, .refused,
    ])
    func stopped(why: GroceryNotDeleted) async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me)
        switch why {
        case .locked: try await world.saveRaw("junk", at: 200, by: me)
        case .unchecked: for relay in world.own { relay.reading = .down }
        default: world.signerRefuses = true
        }
        await delete(world, store)
        #expect(world.published.isEmpty)
        #expect(store.deleteStopped?.why == why)
        #expect(store.list(id)?.rows == ["Milk"])
    }

    @Test("D7: a load brings a newer version after the cook confirms, while a save waits for the signer")
    func loadedWhileSaving() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me)
        let newer = try await GroceryEvents.make(
            G.list(G.item("Milk"), G.item("Bread")).setting(["updatedAt": .int(200)]), keypair: me
        )
        world.before = { step in
            guard step == .sign, world.count(.sign) == 1 else { return }
            store.delete(self.id)
            world.put(newer)
            await store.load()
        }
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(until: { store.deleteStopped != nil })
        #expect(store.deleteStopped?.why == .changed)
        #expect(world.published.isEmpty)
        await world.time.run(until: { !store.hasUnsaved })
        #expect(world.deletions.isEmpty)
        #expect(try await world.list(world.saves.last, me)?.rows == ["Milk ✓", "Bread"])
    }

    @Test("D7: a load brings a newer version after the cook confirms, which the check before the delete missed")
    func loadedWhileChecking() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me)
        for relay in world.own { relay.reading = .answersAfter(5) }
        store.delete(id)
        await world.time.run(0.5)
        // The check has been asked and answers without this one. The load finds it first.
        try await world.save(G.list(G.item("Rice")), at: 200, by: me)
        for relay in world.own { relay.reading = .answers }
        Task { await store.load() }
        for _ in 0..<60 where store.list(id)?.rows != ["Rice"] {
            await world.time.run(0.05)
            try await Task.sleep(for: .milliseconds(2))
        }
        #expect(store.list(id)?.rows == ["Rice"] && store.deleting == [id])
        await world.time.run(until: { store.deleting.isEmpty })
        #expect(world.published.isEmpty)
        #expect(store.deleteStopped?.why == .changed)
        #expect(store.list(id)?.rows == ["Rice"])
    }

    @Test("D8: a newer version arrives while the signer is asking about the delete")
    func changedWhileSigning() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me)
        let newer = try await GroceryEvents.make(G.list(G.item("Rice")).setting(["updatedAt": .int(200)]), keypair: me)
        world.before = { if $0 == .signDeletion { world.put(newer) } }
        await delete(world, store)
        #expect(world.count(.signDeletion) == 1)
        #expect(world.published.isEmpty)
        #expect(store.deleteStopped?.why == .changed)
        #expect(store.list(id)?.rows == ["Rice"])
    }

    @Test("D9: our own save looked failed but had reached a relay")
    func ourOwnSave() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me)
        for relay in world.own { relay.saving = .keepsButNeverAnswers }
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(60)
        #expect(store.isUnsaved(id))
        for relay in world.own { relay.saving = .accepts }
        await delete(world, store)
        #expect(world.saves.count == 1)
        #expect(world.deletions.map(\.createdAt) == world.saves.map(\.createdAt))
        #expect(store.lists.isEmpty && store.notices.isEmpty)
        await world.time.finish { await store.load() }
        #expect(store.lists.isEmpty)
    }

    @Test("D10: a new list no relay was sent is just removed")
    func neverSent() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = await world.loaded(me)
        world.signerRefuses = true
        let new = try #require(store.create(title: "New"))
        await world.time.run(30)
        #expect(store.isUnsaved(new))
        store.delete(new)
        await world.time.run(until: { store.deleting.isEmpty })
        #expect(store.lists.isEmpty && store.deleteStopped == nil && !store.hasUnsaved)
        #expect(world.published.isEmpty)
        #expect(world.count(.signDeletion) == 0)
    }

    @Test("A list can't be edited while it's being deleted")
    func noEditsMeanwhile() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me)
        store.delete(id)
        #expect(store.deleting == [id])
        #expect(!store.setChecked("Milk", in: id, to: true))
        await world.time.run(until: { store.deleting.isEmpty })
        #expect(store.lists.isEmpty)
    }

    // MARK: - Accounts

    @MainActor private final class Counter { var started = 0, ended = 0 }

    private func session(_ world: GroceryWorld, isOn: Bool = true, watchOnly: Bool = false,
                         background: Counter? = nil) -> GrocerySession {
        GrocerySession(hooks: .init(
            isOn: { isOn },
            makeStore: { world.store($0) },
            isSignedIn: { world.signedIn.contains($0) },
            isWatchOnly: { _ in watchOnly },
            keepRunning: { background?.started += 1; return { background?.ended += 1 } }
        ))
    }

    @Test("A1 and A5: edit on one account, then switch at once")
    func switching() async throws {
        let world = GroceryWorld(), me = try world.account(), other = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        let session = session(world)
        let mine = try #require(session.store(for: me))
        await world.time.finish { await mine.load() }
        mine.setChecked("Milk", in: id, to: true)
        let theirs = try #require(session.store(for: other))
        #expect(theirs !== mine && session.parked[me.pubkey] === mine)
        await world.time.run(until: { session.parked.isEmpty })
        await world.time.finish { await theirs.load() }
        await world.time.run(30)
        #expect(world.saves.map(\.pubkey) == [me.pubkey])
        #expect(theirs.lists.isEmpty && theirs.tab == .empty)
        #expect(world.copies[other.pubkey]?.records.isEmpty != false)
    }

    @Test("A2: switch during the check, encrypting, signing or sending", arguments: [0, 1, 2, 3])
    func switchingDuringASave(at point: Int) async throws {
        let world = GroceryWorld(), me = try world.account(), other = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        let session = session(world)
        let mine = try #require(session.store(for: me))
        await world.time.finish { await mine.load() }
        if point == 0 {
            for relay in world.own { relay.reading = .answersAfter(2) }
        } else {
            let step = [GroceryWorld.Step.encrypt, .sign, .publish][point - 1]
            world.before = { if $0 == step { _ = session.store(for: other) } }
        }
        mine.setChecked("Milk", in: id, to: true)
        if point == 0 {
            await world.time.run(3)
            _ = session.store(for: other)
        }
        await world.time.run(until: { !mine.hasUnsaved })
        #expect(world.saves.map(\.pubkey) == [me.pubkey])
        #expect(session.active?.pubkey == other.pubkey)
        #expect(session.active?.lists.isEmpty == true)
    }

    @Test("A3: signed out before it's saved", arguments: [false, true])
    func signedOut(whileSigning: Bool) async throws {
        let world = GroceryWorld(), me = try world.account(), other = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        let session = session(world)
        let mine = try #require(session.store(for: me))
        await world.time.finish { await mine.load() }
        @MainActor func signOut() {
            world.signedIn.remove(me.pubkey)
            world.copies[me.pubkey] = nil
            session.accountChanged(to: other.pubkey)
        }
        if whileSigning { world.before = { if $0 == .sign { signOut() } } }
        mine.setChecked("Milk", in: id, to: true)
        if !whileSigning { signOut() }
        await world.time.run(60)
        #expect(world.published.isEmpty)
        #expect(world.copies[me.pubkey] == nil)
        #expect(mine.lists.isEmpty && !mine.hasUnsaved && session.parked.isEmpty)
    }

    @Test("A3: the account is removed while its save waits for the signer, before the store hears of it")
    func removedWhileSigning() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me)
        world.before = { if $0 == .sign { world.signedIn.remove(me.pubkey) } }
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(60)
        #expect(world.count(.sign) == 1)
        #expect(world.published.isEmpty)
    }

    @Test("A3: signed out during a load, which then stores nothing")
    func signedOutWhileLoading() async throws {
        let world = GroceryWorld(), me = try world.account()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        for relay in world.own { relay.reading = .answersAfter(2) }
        let store = world.store(me)
        Task { await store.load() }
        await world.time.run(1)
        world.signedIn.remove(me.pubkey)
        store.end()
        await world.time.run(60)
        #expect(world.copies.isEmpty && store.lists.isEmpty)
    }

    @Test("A2: the signer answers as another account, for a save and for a delete")
    func signedByAnotherAccount() async throws {
        let world = GroceryWorld(), me = try world.account()
        let store = try await start(world, me)
        world.signsAs = try world.account()
        store.setChecked("Milk", in: id, to: true)
        await world.time.run(60)
        #expect(world.count(.sign) == 1)
        #expect(store.notices[id]?.why == .refused)
        await delete(world, store)
        #expect(store.deleteStopped?.why == .refused)
        #expect(world.published.isEmpty)
        #expect(store.list(id)?.rows == ["Milk ✓"])
    }

    @Test("A6 and U1: a watch-only account, or the switch off, asks relays nothing")
    func off() async throws {
        for (isOn, watchOnly) in [(false, false), (true, true)] {
            let world = GroceryWorld(), me = try world.account()
            let session = session(world, isOn: isOn, watchOnly: watchOnly)
            #expect(session.store(for: me) == nil)
            session.appDidBecomeActive()
            session.appDidEnterBackground()
            session.accountChanged(to: nil)
            await world.time.run(30)
            #expect(world.requestCount == 0 && world.copies.isEmpty)
        }
    }

    @Test func theSwitchIsOff() { #expect(!FeatureFlags.groceryListsEnabled) }

    @Test("S13: going to the background saves at once, inside a background task")
    func background() async throws {
        let world = GroceryWorld(), me = try world.account(), counter = Counter()
        try await world.save(G.list(G.item("Milk")), at: 100, by: me)
        let session = session(world, background: counter)
        let store = try #require(session.store(for: me))
        await world.time.finish { await store.load() }
        store.setChecked("Milk", in: id, to: true)
        session.appDidEnterBackground()
        #expect(counter.started == 1)
        await world.time.run(until: { counter.ended == 1 }, limit: 1.5)
        #expect(world.saves.count == 1)
        #expect(counter.ended == 1)
    }
}
