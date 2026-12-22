import Foundation
import Testing
@testable import wisp

/// Issues #298 and #299: the saved list stores are shared by every account, and an edit
/// publishes a whole list. So a late or missing answer must never change what's loaded.
@Suite(.serialized)
@MainActor
struct SavedListsTests {

    /// Answers for the relays. Nothing here reaches a real one.
    @MainActor
    private final class Relays {
        let a = Relays.person(41), b = Relays.person(42)
        /// Queries for these accounts wait.
        var held: Set<String> = []
        private(set) var waiting = 0
        var events: [NostrEvent] = []
        /// How many relays answer for an account. 0: none of them.
        var responding: [String: Int] = [:]
        private(set) var asked: [NostrFilter] = []
        private(set) var published: [NostrEvent] = []
        /// Runs while an event is being sent.
        var whilePublishing: () async -> Void = {}

        static func person(_ seed: UInt8) -> Keypair {
            let key = Data(repeating: seed, count: 32)
            return Keypair(privkey: Hex.encode(key), pubkey: (try? Schnorr.xonlyPubkey(privkey32: key)).map(Hex.encode) ?? "")
        }

        var requests: AccountRequests {
            AccountRequests(
                isActive: { _ in true },
                readRelays: { _ in [] },
                writeRelays: { _ in [] },
                query: { [self] _, filter, _ in await answer(filter) },
                queryAll: { [self] _, filter, _ in
                    let found = await answer(filter)
                    return (found, responding[filter.authors?.first ?? ""] ?? 0)
                },
                publish: { [self] event, relays, _ in
                    published.append(event)
                    await whilePublishing()
                    return relays
                }
            )
        }

        private func answer(_ filter: NostrFilter) async -> [NostrEvent] {
            asked.append(filter)
            let author = filter.authors?.first ?? ""
            if held.contains(author) {
                waiting += 1
                while held.contains(author) { try? await Task.sleep(for: .milliseconds(5)) }
                waiting -= 1
            }
            return events.filter { $0.pubkey == author && filter.kinds?.contains($0.kind) == true }
        }

        func event(_ kind: Int, by keypair: Keypair, at createdAt: Int = 100, _ tags: [[String]]) async throws -> NostrEvent {
            try await Signer.sign(keypair: keypair, kind: kind, tags: tags, content: "", createdAt: createdAt)
        }

        func forget() async {
            for pubkey in [a.pubkey, b.pubkey] {
                for key in UserDefaults.standard.dictionaryRepresentation().keys where key.hasSuffix(pubkey) {
                    UserDefaults.standard.removeObject(forKey: key)
                }
                await EventStore.shared.removeByAuthor(pubkey)
            }
        }
    }

    private func withRelays(_ test: (Relays) async throws -> Void) async throws {
        let relays = Relays()
        await relays.forget()
        try await test(relays)
        await relays.forget()
    }

    private func eventually(_ done: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// Starts `first` for A, switches to B while its answer is held back, then lets it in.
    private func switchMidway(_ relays: Relays, first: @escaping () async -> Void, then second: () async -> Void) async {
        relays.held = [relays.a.pubkey]
        let late = Task { await first() }
        #expect(await eventually { relays.waiting == 1 })
        await second()
        relays.held = []
        await late.value
    }

    // MARK: Custom emoji (#298)

    private func pack(_ name: String) -> String { "30030:\(String(repeating: "e", count: 64)):\(name)" }

    @Test func emoji_noAnswer_keepsTheSavedList() async throws {
        try await withRelays { relays in
            let a = relays.a, emoji = EmojiRepository(requests: relays.requests)
            let saved = try await relays.event(10030, by: a, [["emoji", "soup", "https://x.test/soup.png"], ["a", pack("one")]])
            await EventStore.shared.persist([saved])
            await emoji.refresh(for: a.pubkey)
            #expect(emoji.directEmojis.map(\.shortcode) == ["soup"])
            #expect(emoji.referencedPackAddrs == [pack("one")])

            try await emoji.addPackReference(pack("two"), keypair: a)
            #expect(relays.published.map(\.tags) == [saved.tags + [["a", pack("two")]]])
            #expect((relays.published.first?.createdAt ?? 0) > saved.createdAt)
        }
    }

    /// Nothing saved on the phone, so only a relay can tell if there's a list.
    @Test func emoji_unknownList_isNeverReplaced() async throws {
        try await withRelays { relays in
            let a = relays.a, emoji = EmojiRepository(requests: relays.requests)
            await emoji.refresh(for: a.pubkey)
            await #expect(throws: EmojiRepository.PublishError.listUnavailable) {
                try await emoji.addPackReference(pack("two"), keypair: a)
            }
            await #expect(throws: EmojiRepository.PublishError.listUnavailable) {
                try await emoji.addDirectEmoji(shortcode: "pie", url: "https://x.test/pie.png", keypair: a)
            }
            #expect(relays.published.isEmpty)

            // Relays are back, with two versions. The edit starts from the newer one.
            relays.responding = [a.pubkey: 1]
            relays.events = [
                try await relays.event(10030, by: a, at: 100, [["a", pack("old")]]),
                try await relays.event(10030, by: a, at: 200, [["a", pack("one")]])
            ]
            try await emoji.addPackReference(pack("two"), keypair: a)
            #expect(relays.published.map(\.tags) == [[["a", pack("one")], ["a", pack("two")]]])
        }
    }

    @Test func emoji_firstList_canBePublished() async throws {
        try await withRelays { relays in
            let a = relays.a, emoji = EmojiRepository(requests: relays.requests)
            relays.responding = [a.pubkey: 1]
            await emoji.refresh(for: a.pubkey)
            try await emoji.addPackReference(pack("one"), keypair: a)
            #expect(relays.published.map(\.tags) == [[["a", pack("one")]]])
            #expect(emoji.referencedPackAddrs == [pack("one")])
        }
    }

    /// `answers`: whether A has a list on relays, or the answer is empty.
    @Test(arguments: [true, false]) func emoji_lateAnswer_leavesTheNewAccountsList(_ answers: Bool) async throws {
        try await withRelays { relays in
            let a = relays.a, b = relays.b, emoji = EmojiRepository(requests: relays.requests)
            // A's are newer, so only the account tells them apart.
            await EventStore.shared.persist([
                try await relays.event(10030, by: a, at: 150, [["a", pack("a-saved")]]),
                try await relays.event(10030, by: b, at: 100, [["a", pack("b")]])
            ])
            if answers { relays.events = [try await relays.event(10030, by: a, at: 200, [["a", pack("a")]])] }
            await switchMidway(relays, first: { await emoji.refresh(for: a.pubkey) }, then: {
                #expect(emoji.referencedPackAddrs == [pack("a-saved")])
                await emoji.refresh(for: b.pubkey)
                #expect(emoji.referencedPackAddrs == [pack("b")], "an older list still replaces A's")
            })
            #expect(emoji.referencedPackAddrs == [pack("b")])
            try await emoji.addPackReference(pack("new"), keypair: b)
            #expect(relays.published.map(\.tags) == [[["a", pack("b")], ["a", pack("new")]]])
        }
    }

    @Test func emoji_editThatFinishesAfterASwitch_leavesTheNewAccountsList() async throws {
        try await withRelays { relays in
            let a = relays.a, b = relays.b, emoji = EmojiRepository(requests: relays.requests)
            await EventStore.shared.persist([
                try await relays.event(10030, by: a, [["a", pack("a")]]),
                try await relays.event(10030, by: b, [["a", pack("b")]])
            ])
            await emoji.refresh(for: a.pubkey)
            relays.whilePublishing = { await emoji.refresh(for: b.pubkey) }
            try await emoji.addPackReference(pack("new"), keypair: a)
            #expect(emoji.referencedPackAddrs == [pack("b")])
            let saved = await EventStore.shared.loadEmojiState(pubkey: a.pubkey).userList
            #expect(saved?.tags == [["a", pack("a")], ["a", pack("new")]], "A's edit is kept for A")
        }
    }

    // MARK: Hashtag sets, favorite relays and relay sets (#299)

    @Test func hashtagSets_lateAnswer_leavesTheNewAccounts() async throws {
        try await withRelays { relays in
            let a = relays.a, b = relays.b, sets = HashtagSetRepository(requests: relays.requests)
            relays.events = [
                try await relays.event(30015, by: a, at: 200, [["d", "food"], ["title", "A's"], ["t", "steak"]]),
                try await relays.event(30015, by: b, at: 100, [["d", "food"], ["title", "B's"], ["t", "tofu"]])
            ]
            await switchMidway(relays, first: { await sets.bootstrap(keypair: a) }, then: { await sets.bootstrap(keypair: b) })
            #expect(sets.hashtagSets.map(\.hashtags) == [["tofu"]])
            let next = HashtagSetRepository(requests: Relays().requests)
            await next.bootstrap(keypair: b)
            #expect(next.hashtagSets.map(\.hashtags) == [["tofu"]], "also what's saved on the phone")
        }
    }

    /// Sign-up makes a set before anything of the new account is loaded.
    @Test func hashtagSets_madeAtSignUp_leaveOutTheOtherAccounts() async throws {
        try await withRelays { relays in
            let a = relays.a, sets = HashtagSetRepository(requests: relays.requests)
            relays.events = [try await relays.event(30015, by: a, [["d", "food"], ["t", "steak"]])]
            await sets.bootstrap(keypair: a)
            #expect(sets.hashtagSets.count == 1)
            // No key, so it's never signed or sent.
            sets.createHashtagSet(name: "Interests", initialHashtags: ["tofu"], keypair: Keypair(privkey: "", pubkey: relays.b.pubkey))
            #expect(sets.hashtagSets.map(\.hashtags) == [["tofu"]])
        }
    }

    @Test func relaySets_lateAnswer_leavesTheNewAccounts() async throws {
        try await withRelays { relays in
            let a = relays.a, b = relays.b, sets = RelaySetRepository(requests: relays.requests)
            func lists(_ keypair: Keypair, at createdAt: Int, _ url: String) async throws -> [NostrEvent] {
                [
                    try await relays.event(10012, by: keypair, at: createdAt, [["relay", url]]),
                    try await relays.event(30002, by: keypair, at: createdAt, [["d", "mine"], ["title", "Mine"], ["relay", url]])
                ]
            }
            relays.events = try await lists(a, at: 200, "wss://a.example.com") + lists(b, at: 100, "wss://b.example.com")
            await switchMidway(relays, first: { await sets.bootstrap(keypair: a) }, then: { await sets.bootstrap(keypair: b) })
            let next = RelaySetRepository(requests: Relays().requests)
            next.hydrateFromDefaultsIfNeeded(pubkey: b.pubkey)
            for repository in [sets, next] {
                #expect(repository.favoriteRelays == ["wss://b.example.com"])
                #expect(repository.relaySets.map(\.relays) == [["wss://b.example.com"]])
            }
        }
    }

    // MARK: Relay settings (#299)

    /// Late answers from relays are covered in `InboxMoverTests`.
    @Test func relaySettings_lateRepair_leavesTheNewAccounts() async throws {
        try await withRelays { relays in
            let a = relays.a, b = relays.b, settings = RelaySettingsRepository()
            func list(_ keypair: Keypair, at createdAt: Int, _ url: String) async throws -> NostrEvent {
                try await relays.event(10002, by: keypair, at: createdAt, [["r", url]])
            }
            let theirs = try await list(b, at: 100, "wss://b.example.com")
            #expect(await settings.fetchLists(pubkey: b.pubkey, sync: false) { _, _ in [theirs] })
            settings.ingestRepublishedRelayList(try await list(a, at: 200, "wss://a.example.com"))
            #expect(settings.generalRelays.map(\.url) == ["wss://b.example.com"])
            settings.ingestRepublishedRelayList(try await list(b, at: 300, "wss://new.example.com"))
            #expect(settings.generalRelays.map(\.url) == ["wss://new.example.com"])
        }
    }
}
