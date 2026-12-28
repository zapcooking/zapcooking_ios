import Foundation
import Testing
@testable import wisp

/// Deleting a Bite, against made-up relays.
@MainActor
struct BiteDeletionTests {
    private nonisolated static let now = 1_800_000_000
    private static func account(_ byte: UInt8) -> Keypair {
        let key = Data(repeating: byte, count: 32)
        return Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(try! Schnorr.xonlyPubkey(privkey32: key)))
    }
    private let me = Self.account(7)
    private let other = Self.account(8)

    private func clip(
        _ n: Int, _ file: String, by keypair: Keypair? = nil, d: String? = nil, kind: Int = 34236, age: Int = 100
    ) -> NostrEvent {
        NostrEvent(
            id: String(repeating: "0", count: 60) + String(1000 + n), pubkey: (keypair ?? me).pubkey, kind: kind, createdAt: Self.now - age,
            tags: (kind == 34236 ? [["d", d ?? "clip-\(n)"]] : []) + [["imeta", "url https://v.example/\(file).mp4", "m video/mp4"], ["t", "foodstr"]],
            content: "", sig: ""
        )
    }

    /// Every relay Bites reads, and what each does with a request.
    private nonisolated final class World: @unchecked Sendable {
        enum Answer { case takes, refuses, takesButDoesntSay }

        private let lock = NSLock()
        private var held: [NostrEvent] = []
        private var answers: [String: Answer] = [:]
        private var requests: [(url: String, event: NostrEvent)] = []
        private var urls = Set<String>()
        private var kept: [String: [NostrEvent]] = [:]

        func hold(_ events: [NostrEvent]) { lock.withLock { held = events } }
        func answer(_ url: String, _ answer: Answer) { lock.withLock { answers[url] = answer } }
        var asked: Set<String> { lock.withLock { urls } }
        var sent: [(url: String, event: NostrEvent)] { lock.withLock { requests } }

        func send(_ event: NostrEvent, _ url: String) -> Bool {
            lock.withLock {
                requests.append((url, event))
                let answer = answers[url] ?? .takes
                if answer != .refuses { kept[url, default: []].append(event) }
                return answer == .takes
            }
        }

        func ask(_ url: String, _ filters: [NostrFilter]) -> BiteAnswer {
            lock.withLock {
                urls.insert(url)
                let ids = filters.compactMap(\.ids).flatMap { $0 }
                let found = ids.isEmpty ? held : (kept[url] ?? []).filter { ids.contains($0.id) }
                return BiteAnswer(events: found, finished: true, count: found.count)
            }
        }
    }

    private final class Phone {
        var account: String?
        var signs = 0
        var refuses = false
        var beforeSigning: () async -> Void = {}
        var recorded: [NostrEvent] = []
        var celebrated = 0
    }

    private let world = World()
    private let phone = Phone()

    init() { phone.account = me.pubkey }

    private var deletion: BiteDeletion {
        let (world, phone) = (world, phone)
        return BiteDeletion(
            ask: { url, filters, _ in world.ask(url, filters) },
            send: { world.send($0, $1) },
            sign: { keypair, tags, date in
                phone.signs += 1
                await phone.beforeSigning()
                if phone.refuses { throw CancellationError() }
                return try await Signer.sign(keypair: keypair, kind: 5, tags: tags, content: "", createdAt: date)
            },
            account: { phone.account },
            now: { Self.now }
        )
    }

    private var dialog: BiteDelete {
        let phone = phone
        return BiteDelete(deletion, record: { phone.recorded.append($0) }, celebrate: { phone.celebrated += 1 })
    }

    private func eventually(_ done: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func opened(_ clip: NostrEvent, seenOn: [String] = []) async -> BiteDelete {
        let dialog = dialog
        dialog.open(clip, seenOn: seenOn, by: me)
        #expect(await eventually { dialog.step == .ready })
        return dialog
    }

    // MARK: - What goes

    @Test func everyVersionAndEveryCopyOfTheVideoGoes_andNothingElse() async {
        let shown = clip(1, "soup", d: "soup")
        let older = clip(2, "first-try", d: "soup", age: 300)
        let plain = clip(3, "soup", kind: 22)
        // A copy of the older version, and an older version of that copy with another file.
        let copy = clip(4, "first-try", d: "again", age: 50)
        let copysPast = clip(5, "bread", d: "again", age: 400)
        let bread = clip(6, "bread", d: "bread")
        let theirs = clip(7, "soup", by: other)
        let note = NostrEvent(id: "n", pubkey: me.pubkey, kind: 1, createdAt: 1, tags: shown.tags, content: "", sig: "")
        world.hold([older, plain, copy, copysPast, bread, theirs, note])
        let doomed = await deletion.doomed(with: shown, seenOn: [])
        #expect(doomed.events.map(\.id) == [copy, shown, plain, older, copysPast].map(\.id))
        #expect(doomed.others == 2)
    }

    @Test func aPlainClipGoesByItself() async {
        let plain = clip(1, "soup", kind: 22)
        world.hold([plain, clip(2, "bread", kind: 22)])
        let doomed = await deletion.doomed(with: plain, seenOn: [])
        #expect(doomed.events.map(\.id) == [plain.id] && doomed.others == 0)
        #expect(BiteDeletion.tags(doomed.events) == [["e", plain.id], ["k", "22"]])
    }

    @Test func theRequestNamesClipsVersionsAndKinds() {
        let (new, old, plain) = (clip(1, "soup", d: "a:b"), clip(2, "soup", d: "a:b", age: 200), clip(3, "soup", kind: 22))
        #expect(BiteDeletion.tags([new, plain, old]) == [
            ["a", "34236:\(me.pubkey):a:b"], ["e", new.id], ["e", plain.id], ["e", old.id], ["k", "34236"], ["k", "22"],
        ])
    }

    @Test func aClipDatedALittleAheadIsCovered_andOneFarAheadDoesntMoveTheDate() {
        #expect(BiteDeletion.date([clip(1, "a"), clip(2, "a", age: -300)], now: Self.now) == Self.now + 300)
        #expect(BiteDeletion.date([clip(1, "a", age: -301), clip(2, "a")], now: Self.now) == Self.now)
    }

    // MARK: - Sending

    @Test func oneSignedRequestGoesToEveryRelayBitesReads() async throws {
        let shown = clip(1, "soup", age: -60)
        let dialog = await opened(shown)
        #expect(world.sent.isEmpty, "nothing is sent before it's confirmed")
        dialog.confirm()
        dialog.confirm()
        #expect(await eventually { !dialog.isOpen && world.sent.count == BitesFeed.sources.count })
        #expect(Set(world.sent.map(\.url)) == Set(BitesFeed.sources.map(\.url)))
        let request = try #require(world.sent.first?.event)
        #expect(world.sent.allSatisfy { $0.event.id == request.id } && phone.signs == 1)
        #expect(request.kind == 5 && request.pubkey == me.pubkey && request.content.isEmpty && request.hasValidSignature())
        #expect(BiteRules.isDeleted(shown, by: request) && request.createdAt == Self.now + 60)
        #expect(phone.recorded.map(\.id) == [request.id] && phone.celebrated == 1)
    }

    /// Up to three, however many a link names. They don't decide.
    @Test func otherRelaysTheClipIsOnAreAskedAndToldToo() async {
        let seenOn = [
            "wss://nos.lol/", "wss://One.example/", "wss://one.example", "https://web.example", "ws://plain.example", "wss://10.0.0.1",
            "wss://two.example", "wss://three.example", "wss://four.example",
        ]
        let all = Set(BitesFeed.sources.map(\.url) + ["wss://one.example", "wss://two.example", "wss://three.example"])
        #expect(Set(BiteDeletion.relays(seenOn: seenOn)) == all && BiteDeletion.relays(seenOn: seenOn).count == all.count)
        for url in BiteDeletion.confirm { world.answer(url, .refuses) }
        let dialog = await opened(clip(1, "soup"), seenOn: seenOn)
        #expect(world.asked == all)
        dialog.confirm()
        #expect(await eventually { dialog.step == .unconfirmed && world.sent.count == all.count })
        #expect(Set(world.sent.map(\.url)) == all && phone.recorded.isEmpty)
    }

    @Test func cancelSendsNothing() async {
        let dialog = await opened(clip(1, "soup"))
        dialog.close()
        dialog.confirm()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(!dialog.isOpen && world.sent.isEmpty && phone.signs == 0)
    }

    @Test func oneRelayIsEnough_andTheRestIsSaid() async {
        world.answer("wss://nos.lol", .refuses)
        world.answer("wss://relay.primal.net", .refuses)
        let dialog = await opened(clip(1, "soup"))
        dialog.confirm()
        #expect(await eventually { dialog.step == .partly })
        #expect(dialog.isOpen && phone.recorded.count == 1 && phone.celebrated == 0)
        dialog.close()
        #expect(!dialog.isOpen)
    }

    /// The other relays Bites reads don't decide.
    @Test func whenNoneTakesItTheClipStays_andTryAgainSendsTheSameRequest() async {
        for url in BiteDeletion.confirm { world.answer(url, .refuses) }
        let dialog = await opened(clip(1, "soup"))
        dialog.confirm()
        #expect(await eventually { dialog.step == .unconfirmed })
        #expect(dialog.isOpen && phone.recorded.isEmpty)
        for url in BiteDeletion.confirm { world.answer(url, .takes) }
        dialog.confirm()
        #expect(await eventually { !dialog.isOpen })
        #expect(phone.signs == 1 && Set(world.sent.map(\.event.id)).count == 1 && phone.recorded.count == 1)
    }

    @Test func aLostAnswerIsLookedUp() async {
        world.answer("wss://nos.lol", .takesButDoesntSay)
        world.answer("wss://relay.nostr.net", .refuses)
        world.answer("wss://relay.primal.net", .refuses)
        let dialog = await opened(clip(1, "soup"))
        dialog.confirm()
        #expect(await eventually { dialog.step == .partly })
        #expect(phone.recorded.count == 1)
    }

    @Test func withoutASignatureNothingIsSent_andItCanBeTriedAgain() async {
        phone.refuses = true
        let dialog = await opened(clip(1, "soup"))
        dialog.confirm()
        #expect(await eventually { dialog.step == .notSigned })
        #expect(dialog.isOpen && world.sent.isEmpty && phone.recorded.isEmpty)
        phone.refuses = false
        dialog.confirm()
        #expect(await eventually { !dialog.isOpen })
        #expect(phone.recorded.count == 1)
    }

    @Test func afterChangingAccountNothingIsSent() async {
        let phone = phone, other = other
        phone.beforeSigning = { phone.account = other.pubkey }
        let dialog = await opened(clip(1, "soup"))
        dialog.confirm()
        #expect(await eventually { !dialog.isOpen })
        #expect(phone.signs == 1 && world.sent.isEmpty && phone.recorded.isEmpty)
        // And from here it isn't even signed.
        let again = await opened(clip(1, "soup"))
        again.confirm()
        #expect(await eventually { !again.isOpen })
        #expect(phone.signs == 1 && world.sent.isEmpty)
    }

    @Test func itStaysOpenWhileItsDeleting() async {
        let dialog = await opened(clip(1, "soup"))
        phone.beforeSigning = { try? await Task.sleep(for: .milliseconds(200)) }
        dialog.confirm()
        dialog.close()
        #expect(dialog.isOpen && dialog.step == .deleting)
        #expect(await eventually { !dialog.isOpen })
        #expect(phone.recorded.count == 1)
    }

    // MARK: - Who sees it, and after

    @Test func onlyTheCreatorIsAsked_withAnAccountThatCanSign() {
        let mine = clip(1, "soup")
        #expect(BiteDelete.isOffered(mine, to: me))
        #expect(!BiteDelete.isOffered(mine, to: other))
        #expect(!BiteDelete.isOffered(mine, to: Keypair(privkey: "", pubkey: me.pubkey)))
        let dialog = dialog
        dialog.open(mine, seenOn: [], by: other)
        #expect(!dialog.isOpen)
    }

    /// A relay can keep serving it.
    @Test func aDeletedClipStaysOutOfBites_unlessAStrangerAskedForIt() async throws {
        let hides = BitesModel.Sources.app.hides
        func fresh() -> NostrEvent {
            NostrEvent(
                id: (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased(), pubkey: me.pubkey, kind: 34236,
                createdAt: Self.now, tags: [["d", UUID().uuidString]], content: "", sig: ""
            )
        }
        func request(_ event: NostrEvent, by keypair: Keypair) throws -> NostrEvent {
            try NostrEvent.sign(
                privkey32: Hex.decode(keypair.privkey) ?? Data(), pubkey: keypair.pubkey, kind: 5, createdAt: Self.now,
                tags: BiteDeletion.tags([event]), content: ""
            )
        }
        let (mine, left) = (fresh(), fresh())
        #expect(!hides(Bite(id: BiteRules.clipKey(mine), event: mine, relays: [])))
        #expect(DeletionTracker.shared.ingest(try request(left, by: other)))
        #expect(DeletionTracker.shared.ingest(try request(mine, by: me)))
        #expect(hides(Bite(id: BiteRules.clipKey(mine), event: mine, relays: [])))
        #expect(!hides(Bite(id: BiteRules.clipKey(left), event: left, relays: [])))
    }

    @Test func itSaysHowManyOtherPostsGo() {
        #expect(!BitesText.deleteBody(others: 0).contains("also"))
        #expect(BitesText.deleteBody(others: 1).hasSuffix("This also deletes 1 other post of the same video."))
        #expect(BitesText.deleteBody(others: 3).hasSuffix("This also deletes 3 other posts of the same video."))
    }
}
