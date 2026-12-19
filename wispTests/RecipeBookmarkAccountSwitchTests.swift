import Foundation
import Testing
@testable import wisp

/// #286: one account's saved recipes must never show in, or be published as,
/// another account's. Two generated keys, fake relays and cache, real signatures.
/// The fake's hooks run in the middle of a load or a write, so every switch
/// happens at an exact step instead of on a timer.
@MainActor
struct RecipeBookmarkAccountSwitchTests {

    private let saved = RecipeBookmarkRepository.defaultListDTag

    /// Every way to change a list, each through the code path the app uses.
    enum Write: CaseIterable {
        case save, unsave, create, createExisting, rename, description, cover, delete

        @MainActor
        func run(_ repo: RecipeBookmarkRepository, as keypair: Keypair) async -> Bool {
            switch self {
            case .save:
                return await repo.mutateList(dTag: RecipeBookmarkRepository.defaultListDTag, coord: "30023:x:new",
                                             desired: true, seedTitleIfNew: "Saved", keypair: keypair)
            case .unsave:
                return await !repo.mutateList(dTag: "weeknight", coord: "30023:x:shared",
                                              desired: false, seedTitleIfNew: nil, keypair: keypair)
            case .create: return await repo.createList(title: "Brunch", seedEvent: nil, keypair: keypair) == "brunch"
            case .createExisting: return await repo.createList(title: "Weeknight", seedEvent: nil, keypair: keypair) == "weeknight"
            case .rename: return await repo.renameList(dTag: "weeknight", newTitle: "Fast", keypair: keypair)
            case .description: return await repo.setListDescription(dTag: "weeknight", summary: "Quick", keypair: keypair)
            case .cover: return await repo.setListCover(dTag: "weeknight", coverCoord: "30023:x:shared", keypair: keypair)
            case .delete: return await repo.deleteList(dTag: "weeknight", keypair: keypair)
            }
        }
    }

    /// No published event holds the other account's recipes or is signed by it.
    private func expectOnly(_ keypair: Keypair, _ events: [NostrEvent], in world: World, not other: String) {
        #expect(!events.isEmpty)
        for event in events {
            #expect(event.pubkey == keypair.pubkey)
            #expect(event.hasValidSignature())
            #expect(!event.tags.contains { $0.contains { $0.contains(other) } }, "\(event.tags)")
        }
    }

    private func lists(_ repo: RecipeBookmarkRepository) -> [String: [String]] {
        Dictionary(uniqueKeysWithValues: repo.lists.map { ($0.dTag, $0.coordinates) })
    }

    // MARK: - After a switch

    /// Account A saves a recipe, the app switches to B, and B saves another.
    @Test func savingAfterASwitch_publishesOnlyTheNewAccountsList() async throws {
        let world = try World()
        let repo = RecipeBookmarkRepository(env: world.env)
        world.cache[world.a.pubkey] = [try world.list(world.a, saved, ["30023:x:a-recipe"], createdAt: 2_000)]
        world.remote[world.b.pubkey] = [try world.list(world.b, saved, ["30023:x:b-recipe"], createdAt: 1_000)]
        repo.paintFromCache(pubkey: world.a.pubkey)
        #expect(repo.bookmarkedCoordinates == ["30023:x:a-recipe"])

        repo.paintFromCache(pubkey: world.b.pubkey)
        #expect(repo.bookmarkedCoordinates.isEmpty, "B sees A's saved recipes")

        _ = await repo.mutateList(dTag: saved, coord: "30023:x:new", desired: true,
                                  seedTitleIfNew: "Saved", keypair: world.b)
        let event = try #require(world.published.last)
        #expect(event.pubkey == world.b.pubkey)
        #expect(RecipeBookmarkRepository.parseCoordinates(event) == ["30023:x:b-recipe", "30023:x:new"])
    }

    @Test(arguments: Write.allCases)
    func everyWriteAfterASwitch_usesTheNewAccountsList(_ write: Write) async throws {
        let world = try World.withLists()
        let repo = RecipeBookmarkRepository(env: world.env)
        await repo.load(pubkey: world.a.pubkey)
        #expect(lists(repo)["weeknight"] == ["30023:x:shared", "30023:x:a-recipe"])

        repo.activate(pubkey: world.b.pubkey)
        #expect(repo.lists.isEmpty)
        #expect(await write.run(repo, as: world.b))
        expectOnly(world.b, world.published, in: world, not: "a-recipe")
        #expect(!repo.lists.contains { $0.coordinates.contains("30023:x:a-recipe") })
    }

    /// Even before anything claims the switch, a write can't start from A's list.
    @Test(arguments: Write.allCases)
    func aWriteForAnotherAccount_leavesTheOwnersListsAlone(_ write: Write) async throws {
        let world = try World.withLists()
        let repo = RecipeBookmarkRepository(env: world.env)
        await repo.load(pubkey: world.a.pubkey)
        let before = lists(repo)
        #expect(await write.run(repo, as: world.b))
        expectOnly(world.b, world.published, in: world, not: "a-recipe")
        #expect(repo.owner == world.a.pubkey)
        #expect(lists(repo) == before)
    }

    @Test func bsListsLoadAfterASwitch_evenWhenAsAreNewer() async throws {
        let world = try World.withLists()
        let repo = RecipeBookmarkRepository(env: world.env)
        await repo.load(pubkey: world.a.pubkey)
        #expect(repo.hasLoaded)

        repo.activate(pubkey: world.b.pubkey)
        #expect(!repo.hasLoaded, "screens skip the load when this stays true")
        #expect(repo.bookmarkedCoordinates.isEmpty)
        await repo.load(pubkey: world.b.pubkey)
        #expect(repo.hasLoaded)
        #expect(lists(repo) == [saved: ["30023:x:b-saved"], "weeknight": ["30023:x:shared", "30023:x:b-recipe"]])
    }

    @Test func switchingBackShowsTheFirstAccountsListsAgain() async throws {
        let world = try World.withLists()
        let repo = RecipeBookmarkRepository(env: world.env)
        await repo.load(pubkey: world.a.pubkey)
        let before = lists(repo)
        await repo.load(pubkey: world.b.pubkey)
        repo.paintFromCache(pubkey: world.a.pubkey)
        #expect(lists(repo) == before)
        #expect(await Write.save.run(repo, as: world.a))
        let event = try #require(world.published.last)
        #expect(event.pubkey == world.a.pubkey)
        #expect(RecipeBookmarkRepository.parseCoordinates(event) == ["30023:x:a-saved", "30023:x:new"])
    }

    /// B's own list can't be found, so there's nothing safe to build on.
    @Test func anUnconfirmedListAfterASwitch_signsNothing() async throws {
        let world = try World.withLists()
        let repo = RecipeBookmarkRepository(env: world.env)
        await repo.load(pubkey: world.a.pubkey)
        repo.activate(pubkey: world.b.pubkey)
        world.relaysDown = true
        #expect(await !Write.save.run(repo, as: world.b))
        #expect(world.published.isEmpty)
        #expect(repo.lastWriteError == RecipeBookmarkRepository.writeUnconfirmedMessage)

        // A's check isn't held back by B's failed one, and B's error isn't A's.
        repo.activate(pubkey: world.a.pubkey)
        #expect(repo.lastWriteError == nil)
        world.relaysDown = false
        world.cache = [:]
        #expect(await Write.save.run(repo, as: world.a))
    }

    /// A relay or cache that hands back someone else's list is ignored.
    @Test func aListSignedBySomeoneElseIsNeverTheBase() async throws {
        let world = try World.withLists()
        let repo = RecipeBookmarkRepository(env: world.env)
        world.remote[world.b.pubkey] = world.remote[world.a.pubkey]
        await repo.load(pubkey: world.b.pubkey)
        #expect(repo.lists.isEmpty)
        #expect(await !Write.save.run(repo, as: world.b))
        world.cache[world.b.pubkey] = world.remote[world.a.pubkey]
        repo.paintFromCache(pubkey: world.b.pubkey)
        #expect(repo.lists.isEmpty)
        #expect(await !Write.save.run(repo, as: world.b))
        #expect(world.published.isEmpty)
    }

    // MARK: - In the middle of a load or a write

    @Test func switchWhileAsListsAreLoading() async throws {
        let world = try World.withLists()
        let repo = RecipeBookmarkRepository(env: world.env)
        world.onFetch = { repo.activate(pubkey: world.b.pubkey) }
        await repo.load(pubkey: world.a.pubkey)
        #expect(repo.owner == world.b.pubkey)
        #expect(repo.lists.isEmpty)
        #expect(repo.bookmarkedCoordinates.isEmpty)
        #expect(!repo.hasLoaded, "A's load must not stand in for B's")
        #expect(!repo.isLoading)
    }

    @Test(arguments: Write.allCases, [World.Step.confirm, .sign, .publish])
    func switchWhileAsWriteIsRunning(_ write: Write, at step: World.Step) async throws {
        let world = try World.withLists()
        let repo = RecipeBookmarkRepository(env: world.env)
        var bWasFree = false
        world.hooks[step] = {
            world.hooks = [:]
            await repo.load(pubkey: world.b.pubkey)
            bWasFree = !repo.isWriting
        }
        #expect(await write.run(repo, as: world.a))
        #expect(bWasFree, "A's write blocked B")
        expectOnly(world.a, world.published, in: world, not: "b-recipe")
        #expect(lists(repo) == [saved: ["30023:x:b-saved"], "weeknight": ["30023:x:shared", "30023:x:b-recipe"]])
        #expect(!repo.isWriting)

        // Back on A, the finished write is there.
        repo.paintFromCache(pubkey: world.a.pubkey)
        let weeknight = repo.lists.first { $0.dTag == "weeknight" }
        switch write {
        case .save: #expect(lists(repo)[saved] == ["30023:x:a-saved", "30023:x:new"])
        case .unsave: #expect(weeknight?.coordinates == ["30023:x:a-recipe"])
        case .create: #expect(lists(repo)["brunch"] == [])
        case .createExisting: #expect(weeknight?.coordinates == ["30023:x:shared", "30023:x:a-recipe"])
        case .rename: #expect(weeknight?.title == "Fast")
        case .description: #expect(weeknight?.summary == "Quick")
        case .cover: #expect(weeknight?.coverCoord == "30023:x:shared")
        case .delete: #expect(weeknight == nil)
        }
    }

    @Test func aFailedWriteOfAs_showsNoErrorToB() async throws {
        let world = try World.withLists()
        let repo = RecipeBookmarkRepository(env: world.env)
        world.hooks[.sign] = {
            repo.activate(pubkey: world.b.pubkey)
            throw Signer.SignerError.noActiveRemoteSigner
        }
        #expect(await !Write.rename.run(repo, as: world.a))
        #expect(repo.lastWriteError == nil)
        #expect(world.published.isEmpty)
    }

    /// A relay that missed the deletion still has the list after switching back.
    @Test func aDeletedListStaysDeletedAfterSwitchingBack() async throws {
        let world = try World.withLists()
        let repo = RecipeBookmarkRepository(env: world.env)
        await repo.load(pubkey: world.a.pubkey)
        #expect(await Write.delete.run(repo, as: world.a))
        await repo.load(pubkey: world.b.pubkey)
        #expect(repo.lists.contains { $0.dTag == "weeknight" }, "A's deletion must not hide B's list")
        await repo.load(pubkey: world.a.pubkey)
        #expect(!repo.lists.contains { $0.dTag == "weeknight" })
    }

    @Test func signingOutClearsEverything() async throws {
        let world = try World.withLists()
        let repo = RecipeBookmarkRepository(env: world.env)
        await repo.load(pubkey: world.a.pubkey)
        world.hooks[.sign] = { repo.reset() }
        _ = await Write.save.run(repo, as: world.a)
        #expect(world.published.last?.pubkey == world.a.pubkey)
        #expect(repo.owner == nil)
        #expect(repo.lists.isEmpty)
        #expect(repo.bookmarkedCoordinates.isEmpty)
        #expect(!repo.hasLoaded)
    }

    // MARK: - Fake relays and cache

    final class World: @unchecked Sendable {
        enum Step: CaseIterable { case confirm, sign, publish }

        let a: Keypair
        let b: Keypair
        var cache: [String: [NostrEvent]] = [:]
        var remote: [String: [NostrEvent]] = [:]
        var published: [NostrEvent] = []
        var relaysDown = false
        var onFetch: () async -> Void = {}
        var hooks: [Step: () async throws -> Void] = [:]

        init() throws {
            func key() throws -> Keypair {
                let priv = Schnorr.randomPrivkey()
                return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
            }
            a = try key()
            b = try key()
        }

        /// Both accounts have the same two lists with different recipes; A's are newer.
        static func withLists() throws -> World {
            let world = try World()
            for (keypair, name, createdAt) in [(world.a, "a", 2_000), (world.b, "b", 1_000)] {
                world.remote[keypair.pubkey] = [
                    try world.list(keypair, RecipeBookmarkRepository.defaultListDTag, ["30023:x:\(name)-saved"], createdAt: createdAt),
                    try world.list(keypair, "weeknight", ["30023:x:shared", "30023:x:\(name)-recipe"], createdAt: createdAt),
                ]
            }
            return world
        }

        func list(_ keypair: Keypair, _ dTag: String, _ coords: [String], createdAt: Int) throws -> NostrEvent {
            try NostrEvent.sign(
                privkey32: #require(Hex.decode(keypair.privkey)), pubkey: keypair.pubkey,
                kind: RecipeBookmarkRepository.listKind, createdAt: createdAt,
                tags: [["d", dTag], ["title", dTag], ["t", "zapcooking"]] + coords.map { ["a", $0] }, content: ""
            )
        }

        private func same(_ event: NostrEvent, _ dTag: String) -> Bool { RecipeBookmarkRepository.hasDTag(event, dTag) }

        var env: RecipeBookmarkRepository.Environment {
            .init(
                confirmList: { author, dTag in
                    try? await self.hooks[.confirm]?()
                    if self.relaysDown { return .unconfirmed }
                    return self.remote[author]?.first { self.same($0, dTag) }.map { .found($0) } ?? .confirmedAbsent
                },
                cachedList: { author, dTag in self.cache[author]?.first { self.same($0, dTag) } },
                cachedLists: { self.cache[$0] ?? [] },
                persist: { event in
                    guard let dTag = RecipeBookmarkRepository.dTagOf(event) else { return }
                    self.cache[event.pubkey, default: []].removeAll { self.same($0, dTag) }
                    self.cache[event.pubkey, default: []].append(event)
                },
                sign: { keypair, kind, tags, content in
                    try await self.hooks[.sign]?()
                    return try await Signer.sign(keypair: keypair, kind: kind, tags: tags, content: content)
                },
                publish: { event in
                    self.published.append(event)
                    try? await self.hooks[.publish]?()
                },
                readRelays: { _ in [] },
                nowMs: { 0 },
                removeCached: { author, dTag in self.cache[author]?.removeAll { self.same($0, dTag) } },
                fetchLists: { _, author in
                    await self.onFetch()
                    return .init(events: self.remote[author] ?? [], confirmed: true)
                }
            )
        }
    }
}
