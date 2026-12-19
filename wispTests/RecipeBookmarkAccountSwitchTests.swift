import Foundation
import Testing
@testable import wisp

/// #286: one account's saved recipes must never show in, or be published as,
/// another account's. Two generated keys, fake relays and cache, real signatures.
@MainActor
struct RecipeBookmarkAccountSwitchTests {

    private let saved = RecipeBookmarkRepository.defaultListDTag

    /// Account A saves a recipe, the app switches to B, and B saves another.
    @Test func savingAfterASwitch_publishesOnlyTheNewAccountsList() async throws {
        let world = try World()
        let repo = RecipeBookmarkRepository(env: world.env)
        world.cache[world.a.pubkey] = [try world.list(world.a, saved, ["30023:x:a-recipe"], createdAt: 2_000)]
        world.remote[world.b.pubkey] = [try world.list(world.b, saved, ["30023:x:b-recipe"], createdAt: 1_000)]
        repo.paintFromCache(pubkey: world.a.pubkey)
        #expect(repo.bookmarkedCoordinates == ["30023:x:a-recipe"])

        world.active = world.b
        repo.paintFromCache(pubkey: world.b.pubkey)
        #expect(repo.bookmarkedCoordinates.isEmpty, "B sees A's saved recipes")

        _ = await repo.mutateList(dTag: saved, coord: "30023:x:new", desired: true,
                                  seedTitleIfNew: "Saved", keypair: world.b)
        let event = try #require(world.published.last)
        #expect(event.pubkey == world.b.pubkey)
        #expect(RecipeBookmarkRepository.parseCoordinates(event) == ["30023:x:b-recipe", "30023:x:new"])
    }

    private final class World: @unchecked Sendable {
        let a: Keypair
        let b: Keypair
        /// What `NostrKey.load()` would return.
        var active: Keypair
        var cache: [String: [NostrEvent]] = [:]
        var remote: [String: [NostrEvent]] = [:]
        var published: [NostrEvent] = []

        init() throws {
            func key() throws -> Keypair {
                let priv = Schnorr.randomPrivkey()
                return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
            }
            a = try key()
            b = try key()
            active = a
        }

        func list(_ keypair: Keypair, _ dTag: String, _ coords: [String], createdAt: Int) throws -> NostrEvent {
            try NostrEvent.sign(
                privkey32: #require(Hex.decode(keypair.privkey)), pubkey: keypair.pubkey,
                kind: RecipeBookmarkRepository.listKind, createdAt: createdAt,
                tags: [["d", dTag], ["title", dTag], ["t", "zapcooking"]] + coords.map { ["a", $0] }, content: ""
            )
        }

        var env: RecipeBookmarkRepository.Environment {
            .init(
                confirmList: { author, dTag in
                    self.remote[author]?.first { RecipeBookmarkRepository.hasDTag($0, dTag) }.map { .found($0) } ?? .confirmedAbsent
                },
                cachedList: { author, dTag in
                    self.cache[author]?.first { RecipeBookmarkRepository.hasDTag($0, dTag) }
                },
                cachedLists: { self.cache[$0] ?? [] },
                persist: { _ in },
                sign: { try await Signer.sign(keypair: self.active, kind: $0, tags: $1, content: $2) },
                publish: { self.published.append($0) },
                readRelays: { [] },
                nowMs: { 0 }
            )
        }
    }
}
