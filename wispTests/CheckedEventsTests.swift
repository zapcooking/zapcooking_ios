import Foundation
import Testing
@testable import wisp

/// The app checks who signed an event before it saves it, shows it
/// or signs a new version of it. Made-up accounts and relays; nothing is sent anywhere.
@Suite(.serialized)
@MainActor
struct CheckedEventsTests {
    private static let old = 1_700_000_000, newer = 1_700_000_100

    enum Bad: CaseIterable { case signature, otherAccount, changed }

    @MainActor
    private final class World {
        let me: Keypair
        var events: [NostrEvent] = []
        var answers = true
        /// These relays don't answer.
        var down: Set<String> = []
        var reads = 0
        var onRead: (() -> Void)?
        private(set) var sent: [NostrEvent] = []
        private var time: TimeInterval = 0

        init() throws { me = try Self.account() }

        static func account() throws -> Keypair {
            let key = Schnorr.randomPrivkey()
            return Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: key)))
        }

        /// The app's own reader, with the built-in relays all sending `events`, or nothing at all.
        var reader: OwnEventReader {
            OwnEventReader(
                reader: RelayReader(
                    transport: RelayReadTransport(
                        subscribe: { [unowned self] _, relays, filters, sink in
                            reads += 1
                            onRead?()
                            for relay in relays where answers && !down.contains(relay) {
                                // Newest first, and no more than asked for, as relays do.
                                for filter in filters {
                                    let found = events.filter { filter.kinds?.contains($0.kind) == true }
                                        .sorted { $0.createdAt > $1.createdAt }
                                    for event in found.prefix(filter.limit ?? .max) { sink.onEvent(event, relay) }
                                }
                                sink.onEose(relay)
                            }
                        },
                        connected: { _ in Set(PlannerRelays.clean(RelayDefaults.indexers + RelayDefaults.defaults)) },
                        unsubscribe: { _ in }
                    ),
                    clock: PlannerClock(now: { [unowned self] in time }, sleep: { [unowned self] in
                        time += $0
                        await Task.yield()
                    })
                ),
                extra: { _ in [] }
            )
        }

        func send(_ event: NostrEvent) { sent.append(event) }

        func signed(_ kind: Int, _ tags: [[String]], _ content: String = "", at date: Int, by keypair: Keypair? = nil) throws -> NostrEvent {
            let keypair = keypair ?? me
            return try NostrEvent.sign(
                privkey32: try #require(Hex.decode(keypair.privkey)), pubkey: keypair.pubkey,
                kind: kind, createdAt: date, tags: tags, content: content
            )
        }

        func bad(_ how: Bad, _ kind: Int, _ tags: [[String]], _ content: String = "", at date: Int) throws -> NostrEvent {
            switch how {
            case .signature:
                return NostrEvent(
                    id: NostrEvent.computeId(pubkey: me.pubkey, createdAt: date, kind: kind, tags: tags, content: content),
                    pubkey: me.pubkey, kind: kind, createdAt: date, tags: tags, content: content,
                    sig: String(repeating: "0", count: 128)
                )
            case .otherAccount:
                return try signed(kind, tags, content, at: date, by: Self.account())
            case .changed:
                let real = try signed(kind, [], "", at: Self.realDate)
                return NostrEvent(id: real.id, pubkey: me.pubkey, kind: kind, createdAt: date, tags: tags, content: content, sig: real.sig)
            }
        }
        private static let realDate = 1_600_000_000

        /// Known write relays, so that nothing is looked up on real ones.
        func knowsWriteRelays() throws {
            #expect(RelayListRepository.shared.ingest(try signed(10002, [["r", "wss://write.example.com"]], at: 1_700_000_000)))
        }

        func save(_ value: Any, _ key: String) { UserDefaults.standard.set(value, forKey: key) }

        /// Removes everything this account left on the simulator.
        func forget() {
            for key in UserDefaults.standard.dictionaryRepresentation().keys where key.contains(me.pubkey) {
                UserDefaults.standard.removeObject(forKey: key)
            }
            FollowsCache.shared.invalidate(pubkey: me.pubkey)
        }
    }

    private func eventually(_ condition: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return condition()
    }

    // MARK: - Choosing

    @Test(arguments: Bad.allCases) func aBadNewerEvent_neverHidesTheGenuineOne(_ how: Bad) throws {
        let world = try World(), me = world.me.pubkey
        let real = try world.signed(3, [["p", "a"]], at: Self.old)
        let bad = try world.bad(how, 3, [["p", "b"]], at: .max)
        #expect(CheckedEvents.newest([bad, real], kind: 3, by: me)?.id == real.id)
        #expect(CheckedEvents.newest([real, bad], kind: 3, by: me)?.id == real.id)
        #expect(CheckedEvents.newestByAuthor([bad, real], kind: 3)[me]?.id == real.id)
        #expect(CheckedEvents.newest([bad], kind: 3, by: me) == nil)
        #expect(CheckedEvents.newest([real], kind: 0, by: me) == nil)
    }

    @Test func theNextDate_neverOverflows() {
        #expect(CheckedEvents.date(after: 0, now: 5) == 5)
        #expect(CheckedEvents.date(after: 9, now: 5) == 10)
        #expect(CheckedEvents.date(after: .max - 1, now: 5) == .max)
        #expect(CheckedEvents.date(after: .max, now: 5) == nil)
    }

    @Test func aSavedDateCounts_onlyWithItsMark() throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        #expect(CheckedMark.date(3, me, saved: 7) == 0)
        CheckedMark.set(3, me, date: 7)
        #expect(CheckedMark.date(3, me, saved: 7) == 7)
        #expect(CheckedMark.date(3, me, saved: 8) == 0, "an older version wrote another list since")
        #expect(CheckedMark.date(10002, me, saved: 7) == 0)
    }

    @Test func reading_tellsNoneFromNoAnswer() async throws {
        let world = try World(), me = world.me.pubkey
        guard case .none = await world.reader.read(3, me) else { Issue.record("wrong answer"); return }
        // Only a bad one arrived, so nothing is certain.
        for how in Bad.allCases {
            world.events = [try world.bad(how, 3, [], at: Self.newer)]
            guard case .failed = await world.reader.read(3, me) else { Issue.record("wrong answer for \(how)"); return }
        }
        world.answers = false
        guard case .failed = await world.reader.read(3, me) else { Issue.record("wrong answer"); return }
    }

    // MARK: - A changed copy that arrives first

    /// A changed copy with the same id. `newSignature`: with another signature.
    private func changedCopy(of event: NostrEvent, _ content: String = "changed", newSignature: Bool = false) -> NostrEvent {
        NostrEvent(
            id: event.id, pubkey: event.pubkey, kind: event.kind, createdAt: event.createdAt, tags: event.tags,
            content: content, sig: newSignature ? String(repeating: "0", count: 128) : event.sig
        )
    }

    /// What each relay sends to one read. They all answer.
    private func read(
        _ sent: [(relay: String, event: NostrEvent)], _ me: String, took: (TimeInterval) -> Void = { _ in }
    ) async throws -> RelayItemRead {
        var time: TimeInterval = 0
        defer { took(time) }
        let relays = ["wss://a.example.com", "wss://b.example.com", "wss://c.example.com"]
        let reader = RelayReader(
            transport: RelayReadTransport(
                subscribe: { _, relays, _, sink in
                    for (relay, event) in sent { sink.onEvent(event, relay) }
                    for relay in relays { sink.onEose(relay) }
                },
                connected: { _ in Set(relays) }, unsubscribe: { _ in }
            ),
            clock: PlannerClock(now: { time }, sleep: { time += $0; await Task.yield() })
        )
        return try #require(await reader.read(
            [me], prefix: "test", filters: [NostrFilter(kinds: [0], authors: [me])], relays: PlannerRelays(own: relays, extra: []),
            item: { $0.pubkey == me ? me : nil }
        )[me])
    }

    @Test(arguments: [false, true]) func aChangedCopyFirst_neverHidesTheGenuineOne(newSignature: Bool) async throws {
        let world = try World(), me = world.me.pubkey
        let real = try world.signed(0, [], "real", at: Self.old), changed = changedCopy(of: real, newSignature: newSignature)
        let one = "wss://a.example.com", other = "wss://b.example.com"

        let found = try await read([(one, changed), (other, real), (other, changed)], me)
        #expect(found.events.map(\.content) == ["real"] && found.sentBad)

        let collector = QueryCollector(eachRelayOnce: false)
        for (relay, event) in [(one, changed), (other, real), (one, changed), (other, real)] { collector.add(event, from: relay) }
        #expect(collector.events.map(\.content) == ["real"])

        let stream = SyncDedupe()
        #expect(stream.insert(changed, from: one) && stream.insert(real, from: other))
        #expect(!stream.insert(real, from: one) && !stream.insert(changed, from: one))

        let subscription = RelaySubscription(id: "test")
        for (relay, event) in [(one, changed), (other, real), (one, changed), (other, real)] { subscription.deliver(event: event, relayUrl: relay) }
        #expect(subscription.yieldedCount == 2)
        subscription.cancel()
        var contents: [String] = []
        for await (event, _) in subscription.events { contents.append(event.content) }
        #expect(contents == ["changed", "real"])
    }

    /// It arrives after the genuine one was checked.
    @Test func aChangedCopyAfterwards_isNeverTakenForChecked() async throws {
        let world = try World(), me = world.me.pubkey
        let real = try world.signed(0, [], "real", at: Self.old)
        let found = try await read([("wss://a.example.com", real), ("wss://b.example.com", changedCopy(of: real))], me)
        #expect(found.events.map(\.content) == ["real"] && found.sentBad)
        let collector = QueryCollector(eachRelayOnce: false)
        collector.add(real, from: "a")
        collector.add(changedCopy(of: real), from: "b")
        #expect(collector.events.map(\.content) == ["real"])
    }

    @Test func aRelayThatKeepsSendingBadCopies_isCutOff_andOthersStillCount() async throws {
        let world = try World(), me = world.me.pubkey
        let real = try world.signed(0, [], "real", at: Self.old), one = "wss://a.example.com", other = "wss://b.example.com"
        var copies = EventCopies()
        #expect(copies.add(changedCopy(of: real), from: one) == .first)
        for n in 0..<EventCopies.badCopies { #expect(copies.add(changedCopy(of: real, "\(n)"), from: one) == .drop) }
        #expect(copies.add(real, from: one) == .drop)
        #expect(copies.add(real, from: other) == .genuine)
        #expect(copies.add(real, from: other) == .drop)

        let flood = (0..<RelayReader.badEvents).map { (relay: one, event: changedCopy(of: real, "\($0)")) }
        let cut = try await read(flood + [(one, real)], me) { #expect($0 == 0, "nobody waits for it any more") }
        #expect(cut.events.isEmpty && cut.sentBad && cut.unfinished == [one])
        #expect(try await read(flood + [(other, real)], me).events.map(\.content) == ["real"])
    }

    // MARK: - Profile

    private let mine = #"{"name":"me","about":"old","lud16":"mine@example.com","pronouns":"they/them"}"#
    private let theirs = #"{"name":"me","about":"old","lud16":"other@example.com","website":"https://other.example.com"}"#

    private func sentProfile(_ world: World) throws -> [String: Any] {
        let event = try #require(world.sent.last)
        #expect(event.kind == 0 && event.pubkey == world.me.pubkey && event.hasValidSignature())
        return try #require(try JSONSerialization.jsonObject(with: Data(event.content.utf8)) as? [String: Any])
    }

    private func editor(_ world: World) -> ProfileEditViewModel {
        ProfileEditViewModel(keypair: world.me, profile: world.reader) { event, relays in
            await world.send(event)
            return relays
        }
    }

    @Test(arguments: Bad.allCases) func aBioEdit_keepsTheMembersOwnProfile(_ how: Bad) async throws {
        let world = try World()
        defer { world.forget() }
        try world.knowsWriteRelays()
        world.events = [
            try world.bad(how, 0, [["from", "bad"]], theirs, at: Self.newer),
            try world.signed(0, [["emoji", "a", "https://a.example.com"]], mine, at: Self.old),
        ]
        let model = editor(world)
        model.about = "new bio"
        #expect(await model.save() != nil)
        let sent = try sentProfile(world)
        #expect(sent as? [String: String] == [
            "name": "me", "about": "new bio", "lud16": "mine@example.com", "pronouns": "they/them",
        ])
        #expect(world.sent.last?.tags.first == ["emoji", "a", "https://a.example.com"])
        #expect(world.sent.last?.tags.contains(["from", "bad"]) == false)
        #expect(ProfileRepository.shared.get(world.me.pubkey)?.about == "new bio")
    }

    /// They got only a bad one: without the member's own, nothing is signed.
    @Test(arguments: Bad.allCases) func onlyABadProfile_isNeverTakenForNone(_ how: Bad) async throws {
        let world = try World()
        defer { world.forget() }
        try world.knowsWriteRelays()
        let real = try world.signed(0, [], mine, at: Self.old)
        world.events = [real] + (0..<5).map { n in try? world.bad(how, 0, [], theirs, at: Self.newer + n) }.compactMap { $0 }
        let model = editor(world)
        model.about = "new bio"
        #expect(await model.save() == nil)
        #expect(world.sent.isEmpty)
        #expect(model.lastError == ProfileEditViewModel.notLoadedMessage)
    }

    @Test func aProfileThatCouldntBeRead_isNotReplaced_andTheTextStays() async throws {
        let world = try World()
        defer { world.forget() }
        try world.knowsWriteRelays()
        world.answers = false
        world.events = [try world.signed(0, [], mine, at: Self.old)]
        let model = editor(world)
        model.about = "new bio"
        #expect(await model.save() == nil)
        #expect(world.sent.isEmpty)
        #expect(model.about == "new bio")
        #expect(model.lastError == ProfileEditViewModel.notLoadedMessage)
        // Trying again works once they answer.
        world.answers = true
        #expect(await model.save() != nil)
        #expect(try sentProfile(world)["lud16"] as? String == "mine@example.com")
        #expect(try sentProfile(world)["about"] as? String == "new bio")
    }

    /// Saved by an older version, and nothing is published for certain.
    @Test func anUncheckedSavedProfile_isUsedWithoutItsAddress() async throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        try world.knowsWriteRelays()
        world.save(["name": "me", "lud16": "other@example.com"], "profile_\(me)")
        world.save(Self.old, "profile_ts_\(me)")
        #expect(ProfileRepository.shared.get(me) == nil)
        #expect(ProfileRepository.shared.storedCreatedAt(me) == 0)
        #expect(ProfileRepository.shared.persistedProfile(for: me)?.name == "me")
        let model = editor(world)
        #expect(model.name == "me" && model.lud16.isEmpty)
        model.about = "new bio"
        #expect(await model.save() != nil)
        #expect(try sentProfile(world) as? [String: String] == ["name": "me", "about": "new bio"])
    }

    @Test func aProfileWithTheLargestDate_isNotReplaced() async throws {
        let world = try World()
        defer { world.forget() }
        world.events = [try world.signed(0, [], mine, at: .max)]
        let model = editor(world)
        model.about = "new bio"
        #expect(await model.save() == nil)
        #expect(world.sent.isEmpty)
        let shown = ProfileEditView.linked(try #require(model.lastError))
        #expect(model.lastError == ProfileEditViewModel.cantReplaceMessage)
        #expect(shown.runs.compactMap(\.link) == [URL(string: "mailto:support@zap.cooking")])
    }

    @Test(arguments: [Bad.signature, .changed]) func aBadProfile_isNotSaved(_ how: Bad) throws {
        let world = try World(), me = world.me.pubkey, profiles = ProfileRepository.shared
        defer { world.forget() }
        profiles.updateFromEvent(try world.bad(how, 0, [], theirs, at: Self.newer))
        #expect(profiles.get(me) == nil)
        profiles.updateFromEvent(try world.signed(0, [], mine, at: Self.old))
        profiles.updateFromEvent(try world.bad(how, 0, [], theirs, at: Self.newer))
        #expect(profiles.get(me)?.lud16 == "mine@example.com")
        #expect(profiles.storedCreatedAt(me) == Self.old)
        profiles.updateFromEvent(try world.signed(0, [], #"{"lud16":"moved@example.com"}"#, at: Self.newer))
        #expect(profiles.get(me)?.lud16 == "moved@example.com")
    }

    /// The cook's address was saved by an older version, and their checked profile hasn't arrived.
    @Test func aZapBeforeTheCheckedProfile_isRefused_withTheReason() async throws {
        let world = try World(), cook = world.me.pubkey, profiles = ProfileRepository.shared
        defer { world.forget() }
        world.save(["name": "cook", "lud16": "other@example.com"], "profile_\(cook)")
        world.save(Self.newer, "profile_ts_\(cook)")
        let sender = try World.account()
        let result = await ZapSender.sendZap(
            keypair: sender, wallet: WalletStore(keypair: sender), recipientPubkey: cook,
            recipientLud16: profiles.get(cook)?.lud16, eventId: nil, amountSats: 21
        )
        guard case .failure(.profileNotLoaded) = result else { Issue.record("\(result)"); return }
        // What the member reads: not that the cook has no address.
        let reason = ZapSender.Failure.profileNotLoaded.localizedDescription
        #expect(ZapAnimationStore.friendlyMessage(for: reason) == reason)
        #expect(reason != ZapSender.Failure.noLightningAddress.localizedDescription)
        // The genuine profile arrives, with an older date than the saved one.
        profiles.updateFromEvent(try world.signed(0, [], mine, at: Self.old))
        guard case .success("mine@example.com") = ZapSender.address(nil, of: cook) else { Issue.record("address"); return }
        profiles.updateFromEvent(try world.signed(0, [], #"{"name":"cook"}"#, at: Self.newer))
        guard case .failure(.noLightningAddress) = ZapSender.address(nil, of: cook) else { Issue.record("no address"); return }
    }

    // MARK: - Follow list

    private func follower(_ world: World) -> FollowSender {
        FollowSender(lists: world.reader) { event, relays in
            await world.send(event)
            return relays
        }
    }

    private func follows(in event: NostrEvent?) -> Set<String> {
        Set(event.map(FollowsCache.follows(in:)) ?? [])
    }

    @Test(arguments: Bad.allCases) func aFollow_keepsTheMembersFollows(_ how: Bad) async throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        try world.knowsWriteRelays()
        // What an older version saved.
        world.save(["stranger"], "follow_pubkeys_\(me)")
        world.save(Self.newer, "follow_pubkeys_ts_\(me)")
        world.events = [
            try world.bad(how, 3, [["p", "stranger"]], at: Self.newer),
            try world.signed(3, [["p", "a"], ["p", "b"]], at: Self.old),
        ]
        #expect(!FollowsCache.shared.reconcile(pubkey: me, with: world.events[0]))
        try await follower(world).follow("c", keypair: world.me)
        #expect(follows(in: world.sent.last) == ["a", "b", "c", me])
        #expect(world.sent.last?.hasValidSignature() == true)
        #expect(FollowsCache.shared.followsSet(for: me) == ["a", "b", "c"])
        #expect(UserDefaults.standard.stringArray(forKey: CheckedMark.oldKey("follow_pubkeys_\(me)")) == ["stranger"])
        // From here the list on this phone is known to be right.
        let reads = world.reads
        try await follower(world).unfollow("a", keypair: world.me)
        #expect(follows(in: world.sent.last) == ["b", "c", me])
        #expect(world.reads == reads)
    }

    @Test func aFollowListThatCouldntBeRead_isNotReplaced() async throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        try world.knowsWriteRelays()
        world.answers = false
        world.save(["a"], "follow_pubkeys_\(me)")
        world.save(Self.old, "follow_pubkeys_ts_\(me)")
        await #expect(throws: FollowSender.SendError.listUnknown) { try await follower(world).follow("c", keypair: world.me) }
        #expect(world.sent.isEmpty)
        #expect(FollowsCache.shared.followsSet(for: me) == ["a"])
        // Nothing is published for certain: what's saved is all there is.
        world.answers = true
        try await follower(world).follow("c", keypair: world.me)
        #expect(follows(in: world.sent.last) == ["a", "c", me])
    }

    @Test func aFollowListWithTheLargestDate_isNotReplaced() async throws {
        let world = try World()
        defer { world.forget() }
        world.events = [try world.signed(3, [["p", "a"]], at: .max)]
        await #expect(throws: FollowSender.SendError.cantReplace) { try await follower(world).follow("c", keypair: world.me) }
        #expect(world.sent.isEmpty)
    }

    /// Relays that still have an old list answer first. Only the certain read may go back to an
    /// older date than the saved one.
    @Test func anOldFollowListAfterTheUpdate_isNotBuiltOn() async throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        try world.knowsWriteRelays()
        world.save(["a", "b"], "follow_pubkeys_\(me)")
        world.save(Self.newer, "follow_pubkeys_ts_\(me)")
        let stale = try world.signed(3, [["p", "a"]], at: Self.old)
        #expect(!FollowsCache.shared.reconcile(pubkey: me, with: stale))
        #expect(FollowsCache.shared.followsSet(for: me) == ["a", "b"])
        world.events = [try world.signed(3, [["p", "a"], ["p", "b"]], at: Self.newer), stale]
        try await follower(world).follow("c", keypair: world.me)
        #expect(follows(in: world.sent.last) == ["a", "b", "c", me])
    }

    @Test func anUncheckedFollowListWithAFarDate_isReplacedAtTheStart() async throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        world.save(["stranger"], "follow_pubkeys_\(me)")
        world.save(Int.max, "follow_pubkeys_ts_\(me)")
        let real = try world.signed(3, [["p", "a"]], at: Self.old)
        world.events = [real]
        #expect(!FollowsCache.shared.reconcile(pubkey: me, with: real))
        world.answers = false
        #expect(await !follower(world).checkSavedList(of: me))
        #expect(FollowsCache.shared.followsSet(for: me) == ["stranger"], "kept until the next start")
        world.answers = true
        #expect(await follower(world).checkSavedList(of: me))
        #expect(FollowsCache.shared.followsSet(for: me) == ["a"])
        let reads = world.reads
        #expect(await !follower(world).checkSavedList(of: me))
        #expect(world.reads == reads, "only an unchecked list is read")
        #expect(world.sent.isEmpty)
    }

    /// The relay with the newest list is down at the start. The edit after it still decides by itself.
    @Test(arguments: [false, true]) func atTheStart_anOlderListIsNoAnswer_whileARelayIsDown(farDate: Bool) async throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        try world.knowsWriteRelays()
        world.save(["a", "b"], "follow_pubkeys_\(me)")
        world.save(farDate ? Int.max : Self.newer, "follow_pubkeys_ts_\(me)")
        world.events = [try world.signed(3, [["p", "a"]], at: Self.old)]
        world.down = [RelayDefaults.indexers[0]]
        // A date that can't be right doesn't protect the saved list.
        #expect(await follower(world).checkSavedList(of: me) == farDate)
        #expect(FollowsCache.shared.followsSet(for: me) == (farDate ? ["a"] : ["a", "b"]))
        // Everyone answers, so the saved one really isn't published.
        world.down = []
        _ = await follower(world).checkSavedList(of: me)
        #expect(FollowsCache.shared.followsSet(for: me) == ["a"])
    }

    /// The profile page's button.
    @Test(arguments: [true, false]) func aFollowThatDidntGoThrough_leavesTheButtonAsItWas(following: Bool) async throws {
        let world = try World(), me = world.me.pubkey, cook = String(repeating: "d", count: 64)
        defer { world.forget() }
        try world.knowsWriteRelays()
        world.save(following ? ["a", cook] : ["a"], "follow_pubkeys_\(me)")
        world.save(Self.old, "follow_pubkeys_ts_\(me)")
        world.answers = false
        let page = ProfileViewModel(pubkey: cook, activeUserPubkey: me)
        page.youFollow = following
        #expect(await page.toggleFollow(keypair: world.me, sender: follower(world)) == "Couldn't update your follows")
        #expect(page.youFollow == following)
        #expect(FollowsCache.shared.followsSet(for: me).contains(cook) == following)
        #expect(world.sent.isEmpty)
    }

    /// The change is saved on this phone, so the button shows it.
    @Test(arguments: [true, false]) func aFollowThatRelaysReject_staysOnTheButton(following: Bool) async throws {
        let world = try World(), me = world.me.pubkey, cook = String(repeating: "d", count: 64)
        defer { world.forget() }
        try world.knowsWriteRelays()
        FollowsCache.shared.update(pubkey: me, follows: following ? ["a", cook] : ["a"], createdAt: Self.old)
        let page = ProfileViewModel(pubkey: cook, activeUserPubkey: me)
        page.youFollow = following
        let rejected = FollowSender(lists: world.reader) { event, _ in
            await world.send(event)
            return []
        }
        #expect(await page.toggleFollow(keypair: world.me, sender: rejected) == "Relays rejected the update")
        #expect(page.youFollow == !following)
        #expect(FollowsCache.shared.followsSet(for: me).contains(cook) == !following)
        // Trying again goes the other way.
        #expect(await page.toggleFollow(keypair: world.me, sender: follower(world)) == nil)
        #expect(page.youFollow == following)
    }

    // MARK: - Mutes and blocks

    private let a = String(repeating: "a", count: 64), b = String(repeating: "b", count: 64), c = String(repeating: "c", count: 64)

    private func openMutes(_ world: World) throws -> MuteRepository {
        let mutes = MuteRepository(list: world.reader) { event, _ in await world.send(event) }
        mutes.bind(activePubkey: world.me.pubkey, privkey32: Hex.decode(world.me.privkey), keypair: world.me)
        return mutes
    }

    private func close(_ mutes: MuteRepository, _ world: World) {
        mutes.unbind()
        SafetyFilter.shared.install(.empty)
        world.forget()
    }

    private func muteList(_ world: World, _ pubkeys: Set<String>, words: Set<String> = [], at date: Int) async throws -> NostrEvent {
        try await Nip51Mute.buildSignedMuteEvent(
            keypair: world.me, blockedPubkeys: pubkeys, mutedWords: words, mutedThreads: [], createdAt: date
        )
    }

    private func sentMutes(_ world: World) async throws -> Nip51Mute.Lists {
        let event = try #require(world.sent.last)
        #expect(event.hasValidSignature())
        return try await Nip51Mute.decryptAndParse(event: event, keypair: world.me)
    }

    @Test(arguments: Bad.allCases, ["", "junk"]) func aNewBlock_keepsTheOldOnes(_ how: Bad, content: String) async throws {
        let world = try World()
        try world.knowsWriteRelays()
        let mutes = try openMutes(world)
        defer { close(mutes, world) }
        await mutes.merge(event: try await muteList(world, [a], words: ["spam"], at: Self.old), keypair: world.me, certain: false)
        await mutes.merge(event: try world.bad(how, 10000, [], content, at: Self.newer), keypair: world.me, certain: false)
        #expect(mutes.blockedPubkeys == [a] && mutes.mutedWords == ["spam"])
        mutes.blockUser(b, context: .profile)
        #expect(await eventually { !world.sent.isEmpty })
        #expect(try await sentMutes(world) == .init(pubkeys: [a, b], words: ["spam"]))
        #expect(world.reads == 0, "the list here is a checked one")
    }

    /// Works on the phone straight away, and is published once the list has been read.
    @Test func aBlockBeforeTheListIsKnown_waitsForIt() async throws {
        let world = try World()
        try world.knowsWriteRelays()
        world.events = [try await muteList(world, [a], at: Self.old)]
        world.answers = false
        let mutes = try openMutes(world)
        defer { close(mutes, world) }
        mutes.blockUser(b, context: .profile)
        #expect(mutes.isBlocked(b))
        #expect(await eventually { world.reads == 1 })
        try await Task.sleep(for: .milliseconds(200))
        #expect(world.sent.isEmpty)
        // It's still there after a restart, and goes out with the next read that works.
        mutes.unbind()
        world.answers = true
        let restarted = try openMutes(world)
        #expect(restarted.isBlocked(b))
        await restarted.republish()
        #expect(await eventually { !world.sent.isEmpty })
        #expect(try await sentMutes(world).pubkeys == [a, b])
        #expect(restarted.blockedPubkeys == [a, b])
        restarted.unbind()
    }

    @Test func mutesFromAnOlderVersion_areKept_andUnmutingStillWorks() async throws {
        let world = try World(), me = world.me.pubkey
        try world.knowsWriteRelays()
        world.save([a, b], MuteRepository.pubkeysKey(me))
        world.save(Self.newer, MuteRepository.updatedAtKey(me))
        world.events = [try await muteList(world, [c], at: Self.old)]
        let mutes = try openMutes(world)
        defer { close(mutes, world) }
        #expect(mutes.lastUpdatedAt == 0)
        await mutes.merge(event: world.events[0], keypair: world.me, certain: true)
        #expect(mutes.blockedPubkeys == [a, b, c])
        #expect(world.sent.isEmpty, "nothing is published by itself")
        mutes.unblockUser(a)
        #expect(await eventually { !world.sent.isEmpty })
        #expect(try await sentMutes(world).pubkeys == [b, c])
        #expect(mutes.blockedPubkeys == [b, c])
    }

    @Test func aFirstBlock_whenNothingIsPublished() async throws {
        let world = try World()
        try world.knowsWriteRelays()
        let mutes = try openMutes(world)
        defer { close(mutes, world) }
        mutes.blockUser(a, context: .profile)
        #expect(await eventually { !world.sent.isEmpty })
        #expect(try await sentMutes(world).pubkeys == [a])
    }

    @Test func twoQuickBlocks_areBothPublished_withDifferentDates() async throws {
        let world = try World()
        try world.knowsWriteRelays()
        let mutes = try openMutes(world)
        defer { close(mutes, world) }
        await mutes.merge(event: try await muteList(world, [a], at: Self.old), keypair: world.me, certain: false)
        mutes.blockUser(b, context: .profile)
        mutes.blockUser(c, context: .profile)
        var newest: NostrEvent? { world.sent.max { $0.createdAt < $1.createdAt } }
        var all = false
        for _ in 0..<100 where !all {
            try await Task.sleep(for: .milliseconds(20))
            guard let newest else { continue }
            all = try await Nip51Mute.decryptAndParse(event: newest, keypair: world.me).pubkeys == [a, b, c]
        }
        #expect(all)
        #expect(Set(world.sent.map(\.createdAt)).count == world.sent.count)
    }

    /// Blocks and unblocks that wait are dropped once the published list has them. Kept any
    /// longer, they'd undo what the member changes on another device.
    @Test func whatIsPublishedAlready_stopsWaiting() async throws {
        let world = try World(), me = world.me.pubkey
        try world.knowsWriteRelays()
        world.save([a, b], MuteRepository.pubkeysKey(me))
        world.save(Self.old, MuteRepository.updatedAtKey(me))
        world.answers = false
        var mutes = try openMutes(world)
        defer { close(mutes, world) }
        mutes.unblockUser(b)
        mutes.blockUser(c, context: .profile)
        #expect(await eventually { world.reads > 0 })
        // The member made the same changes elsewhere too.
        await mutes.merge(event: try await muteList(world, [a, c], at: Self.newer), keypair: world.me, certain: true)
        #expect(mutes.blockedPubkeys == [a, c])
        // Then they blocked b again there, and unblocked a and c. Also after a restart.
        mutes.unbind()
        mutes = try openMutes(world)
        await mutes.merge(event: try await muteList(world, [b], at: Self.newer + 1), keypair: world.me, certain: false)
        #expect(mutes.blockedPubkeys == [b])
        world.answers = true
        await mutes.republish()
        #expect(try await sentMutes(world).pubkeys == [b])
    }

    /// A quick read brought a list that is newer than the saved one, but not the newest.
    @Test func aQuickRead_neverEndsTheWaiting() async throws {
        let world = try World(), me = world.me.pubkey
        try world.knowsWriteRelays()
        world.save([a, b], MuteRepository.pubkeysKey(me))
        world.save(Self.old, MuteRepository.updatedAtKey(me))
        let mutes = try openMutes(world)
        defer { close(mutes, world) }
        await mutes.merge(event: try await muteList(world, [a, b], at: Self.old + 1), keypair: world.me, certain: false)
        await mutes.merge(event: try await muteList(world, [c], at: Self.newer), keypair: world.me, certain: false)
        #expect(mutes.blockedPubkeys == [a, b, c], "losing a block is worse than one too many")
    }

    @Test func anOldMuteListAfterTheUpdate_isNotBuiltOn() async throws {
        let world = try World(), me = world.me.pubkey
        try world.knowsWriteRelays()
        world.save([a], MuteRepository.pubkeysKey(me))
        world.save(Self.newer, MuteRepository.updatedAtKey(me))
        let stale = try await muteList(world, [b], at: Self.old)
        world.events = [try await muteList(world, [a, c], at: Self.newer + 1), stale]
        let mutes = try openMutes(world)
        defer { close(mutes, world) }
        await mutes.merge(event: stale, keypair: world.me, certain: false)
        #expect(mutes.lastUpdatedAt == 0 && mutes.blockedPubkeys == [a])
        mutes.unblockUser(a)
        #expect(await eventually { !world.sent.isEmpty })
        #expect(try await sentMutes(world).pubkeys == [c])
    }

    /// The app start: a quick read, then the certain one, and only then the subscription.
    @Test func theStart_readsTheListForCertain() async throws {
        let world = try World(), me = world.me.pubkey
        world.save([a], MuteRepository.pubkeysKey(me))
        world.save(Int.max, MuteRepository.updatedAtKey(me))
        let real = try await muteList(world, [b], at: Self.old)
        world.events = [real]
        var requests = AccountRequests()
        requests.writeRelays = { _ in [] }
        requests.query = { _, _, _ in [real] }
        requests.subscribe = { _, _, id, _ in RelaySubscription(id: id) }
        requests.isActive = { _ in true }
        let mutes = MuteRepository(requests: requests, list: world.reader) { event, _ in await world.send(event) }
        defer { close(mutes, world) }
        mutes.bind(activePubkey: me, privkey32: Hex.decode(world.me.privkey), keypair: world.me)
        mutes.startSync(keypair: world.me)
        #expect(await eventually { mutes.lastUpdatedAt == Self.old })
        #expect(mutes.blockedPubkeys == [a, b])
        #expect(world.sent.isEmpty)
        // Checked by now, so the next start doesn't read it again.
        let reads = world.reads
        mutes.bind(activePubkey: me, privkey32: Hex.decode(world.me.privkey), keypair: world.me)
        mutes.startSync(keypair: world.me)
        try await Task.sleep(for: .milliseconds(200))
        #expect(world.reads == reads)
    }

    /// A relay is down at the start, so an older list is no answer. That mustn't hold back a block
    /// made before the start, or while the start is reading.
    @Test(arguments: [false, true]) func aBlockAroundTheStart_isPublished(duringTheRead: Bool) async throws {
        let world = try World(), me = world.me.pubkey
        try world.knowsWriteRelays()
        world.save([a], MuteRepository.pubkeysKey(me))
        world.save(Self.newer, MuteRepository.updatedAtKey(me))
        world.events = [try await muteList(world, [b], at: Self.old)]
        world.down = [RelayDefaults.indexers[0]]
        var requests = AccountRequests()
        requests.writeRelays = { _ in [] }
        requests.query = { _, _, _ in [] }
        requests.subscribe = { _, _, id, _ in RelaySubscription(id: id) }
        requests.isActive = { _ in true }
        let mutes = MuteRepository(requests: requests, list: world.reader) { event, _ in await world.send(event) }
        defer { close(mutes, world) }
        mutes.bind(activePubkey: me, privkey32: Hex.decode(world.me.privkey), keypair: world.me)
        if duringTheRead {
            world.onRead = { [c] in
                world.onRead = nil
                mutes.blockUser(c, context: .profile)
            }
        } else {
            world.answers = false
            mutes.blockUser(c, context: .profile)
            #expect(await eventually { world.reads == 1 })
            try await Task.sleep(for: .milliseconds(200))
            #expect(world.sent.isEmpty)
            mutes.bind(activePubkey: me, privkey32: Hex.decode(world.me.privkey), keypair: world.me)
            world.answers = true
        }
        mutes.startSync(keypair: world.me)
        #expect(await eventually { !world.sent.isEmpty })
        #expect(try await sentMutes(world).pubkeys == [a, b, c])
    }

    // MARK: - Relay lists

    @Test(arguments: [10002, 10006, 10007, 10050], Bad.allCases)
    func aBadRelayList_neverReplacesTheGenuineOne(kind: Int, how: Bad) async throws {
        let world = try World()
        defer { world.forget() }
        let tag = kind == 10002 ? "r" : "relay"
        let real = try world.signed(kind, [[tag, "wss://real.example.com"]], at: Self.old)
        let bad = try world.bad(how, kind, [[tag, "wss://bad.example.com"]], at: .max)
        for sync in [false, true] {
            let settings = RelaySettingsRepository(published: world.reader) { event, _ in await world.send(event) }
            #expect(await settings.fetchLists(pubkey: world.me.pubkey, sync: sync) { _, _ in [bad, real] })
            #expect(relays(settings, kind) == ["wss://real.example.com"])
            #expect(await settings.fetchLists(pubkey: world.me.pubkey, sync: sync) { _, _ in [bad] })
            #expect(relays(settings, kind) == ["wss://real.example.com"])
        }
    }

    private func relays(_ settings: RelaySettingsRepository, _ kind: Int) -> [String] {
        switch kind {
        case 10002: settings.generalRelays.map(\.url)
        case 10006: settings.blockedRelays
        case 10007: settings.searchRelays
        default: settings.dmRelays
        }
    }

    private func add(_ settings: RelaySettingsRepository, _ kind: Int, _ world: World) {
        let url = "wss://added.example.com"
        switch kind {
        case 10002: settings.addGeneralRelay(url, keypair: world.me)
        case 10006: settings.addBlockedRelay(url, keypair: world.me)
        case 10007: settings.addSearchRelay(url, keypair: world.me)
        default: settings.addDmRelay(url, keypair: world.me)
        }
    }

    /// What an older version saved for one of the four lists.
    private func saveUnchecked(_ world: World, _ kind: Int, _ urls: [String], at date: Int = Self.newer) throws {
        let name = [10002: "general", 10006: "blocked", 10007: "search", 10050: "dm"][kind]!, me = world.me.pubkey
        if kind == 10002 {
            world.save(try JSONEncoder().encode(urls.map { GeneralRelay(url: $0, read: true, write: true, auth: false) }), "relay_settings_general_\(me)")
        } else {
            world.save(urls, "relay_settings_\(name)_\(me)")
        }
        world.save(date, "relay_settings_\(name)_ts_\(me)")
    }

    @Test(arguments: [10002, 10006, 10007, 10050])
    func aChangeAfterAnUncheckedList_buildsOnTheGenuineOne(kind: Int) async throws {
        let world = try World()
        defer { world.forget() }
        try saveUnchecked(world, kind, ["wss://bad.example.com"])
        world.events = [try world.signed(kind, [[kind == 10002 ? "r" : "relay", "wss://real.example.com"]], at: Self.old)]
        let settings = RelaySettingsRepository(published: world.reader) { event, _ in await world.send(event) }
        settings.ensureLoaded(pubkey: world.me.pubkey)
        add(settings, kind, world)
        #expect(await eventually { !world.sent.isEmpty })
        #expect(relays(settings, kind) == ["wss://real.example.com", "wss://added.example.com"])
        #expect(world.sent.last?.tags.filter { ["r", "relay"].contains($0[0]) }.map { $0[1] } == relays(settings, kind))
        #expect(settings.changeFailures == 0 && settings.waitingChanges == 0)
    }

    @Test(arguments: [10002, 10006, 10007, 10050])
    func aChangeWhenTheListCantBeRead_signsNothing(kind: Int) async throws {
        let world = try World()
        defer { world.forget() }
        try saveUnchecked(world, kind, ["wss://saved.example.com"])
        world.answers = false
        let settings = RelaySettingsRepository(published: world.reader) { event, _ in await world.send(event) }
        settings.ensureLoaded(pubkey: world.me.pubkey)
        add(settings, kind, world)
        #expect(await eventually { settings.changeFailures == 1 })
        #expect(relays(settings, kind) == ["wss://saved.example.com"])
        #expect(world.sent.isEmpty)
        // Nothing is published for certain: what's on the screen is what gets signed.
        world.answers = true
        add(settings, kind, world)
        #expect(await eventually { !world.sent.isEmpty })
        #expect(relays(settings, kind) == ["wss://saved.example.com", "wss://added.example.com"])
        #expect(world.sent.last?.tags.filter { ["r", "relay"].contains($0[0]) }.map { $0[1] } == relays(settings, kind))
    }

    @Test(arguments: [10002, 10006, 10007, 10050], [false, true])
    func anOldRelayListAfterTheUpdate_isNotBuiltOn(kind: Int, sync: Bool) async throws {
        let world = try World()
        defer { world.forget() }
        let tag = kind == 10002 ? "r" : "relay"
        try saveUnchecked(world, kind, ["wss://saved.example.com"])
        let stale = try world.signed(kind, [[tag, "wss://stale.example.com"]], at: Self.old)
        world.events = [stale, try world.signed(kind, [[tag, "wss://newest.example.com"]], at: Self.newer + 1)]
        let settings = RelaySettingsRepository(published: world.reader) { event, _ in await world.send(event) }
        #expect(await settings.fetchLists(pubkey: world.me.pubkey, sync: sync) { _, _ in [stale] })
        #expect(relays(settings, kind) == ["wss://saved.example.com"])
        add(settings, kind, world)
        #expect(await eventually { !world.sent.isEmpty })
        #expect(relays(settings, kind) == ["wss://newest.example.com", "wss://added.example.com"])
    }

    @Test(arguments: [10002, 10006, 10007, 10050])
    func atTheStart_anOlderRelayListIsNoAnswer_whileARelayIsDown(kind: Int) async throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        try saveUnchecked(world, kind, ["wss://saved.example.com"])
        world.events = [try world.signed(kind, [[kind == 10002 ? "r" : "relay", "wss://stale.example.com"]], at: Self.old)]
        world.down = [RelayDefaults.indexers[0]]
        let settings = RelaySettingsRepository(published: world.reader) { event, _ in await world.send(event) }
        settings.ensureLoaded(pubkey: me)
        await settings.checkSavedLists(me)
        #expect(relays(settings, kind) == ["wss://saved.example.com"])
        world.down = []
        await settings.checkSavedLists(me)
        #expect(relays(settings, kind) == ["wss://stale.example.com"])
    }

    @Test(arguments: [10002, 10006, 10007, 10050])
    func anUncheckedRelayListWithAFarDate_isReplacedAtTheStart(kind: Int) async throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        try saveUnchecked(world, kind, ["wss://bad.example.com"], at: .max)
        let real = try world.signed(kind, [[kind == 10002 ? "r" : "relay", "wss://real.example.com"]], at: Self.old)
        world.events = [real]
        world.answers = false
        let settings = RelaySettingsRepository(published: world.reader) { event, _ in await world.send(event) }
        #expect(await settings.fetchLists(pubkey: me, sync: false) { _, _ in [real] })
        await settings.checkSavedLists(me)
        #expect(relays(settings, kind) == ["wss://bad.example.com"], "kept until the next start")
        if kind == 10002 {
            // Saving something else about it doesn't make the date unknown.
            settings.toggleGeneralAuth("wss://bad.example.com")
            #expect(await settings.fetchLists(pubkey: me, sync: false) { _, _ in [real] })
            #expect(relays(settings, kind) == ["wss://bad.example.com"])
        }
        world.answers = true
        let restarted = RelaySettingsRepository(published: world.reader) { event, _ in await world.send(event) }
        restarted.ensureLoaded(pubkey: me)
        await restarted.checkSavedLists(me)
        #expect(relays(restarted, kind) == ["wss://real.example.com"])
        let reads = world.reads
        await restarted.checkSavedLists(me)
        #expect(world.reads == reads, "only unchecked lists are read")
        #expect(world.sent.isEmpty)
    }

    /// The list other parts of the app use for routing.
    @Test func anOldGeneralList_onlyReplacesAnUncheckedOneWhenItIsCertain() throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        world.save(["r": ["wss://saved.example.com"], "w": ["wss://saved.example.com"], "t": Self.newer] as [String: Any], "relaylist_\(me)")
        let stale = try world.signed(10002, [["r", "wss://stale.example.com"]], at: Self.old)
        let own = RelayListRepository(isOwn: { $0 == me })
        #expect(!own.ingest(stale))
        #expect(own.cachedStrictWriteRelays(me) == ["wss://saved.example.com"])
        #expect(own.ingest(stale, certain: true))
        // Nobody reads other people's lists for certain, so those take any genuine one.
        world.save(["r": ["wss://saved.example.com"], "w": ["wss://saved.example.com"], "t": Self.newer] as [String: Any], "relaylist_\(me)")
        #expect(RelayListRepository(isOwn: { _ in false }).ingest(stale))
    }

    @Test func aRelayListWithTheLargestDate_isNotReplaced() async throws {
        let world = try World()
        defer { world.forget() }
        let list = try world.signed(10050, [["relay", "wss://real.example.com"]], at: .max)
        let settings = RelaySettingsRepository(published: world.reader) { event, _ in await world.send(event) }
        #expect(await settings.fetchLists(pubkey: world.me.pubkey, sync: false) { _, _ in [list] })
        add(settings, 10050, world)
        #expect(settings.changeFailures == 1)
        #expect(settings.dmRelays == ["wss://real.example.com"])
        #expect(world.sent.isEmpty)
    }

    @Test(arguments: [Bad.signature, .changed]) func aBadGeneralList_isNeverUsedForRouting(_ how: Bad) throws {
        let world = try World(), me = world.me.pubkey, lists = RelayListRepository.shared
        defer { world.forget() }
        #expect(!lists.ingest(try world.bad(how, 10002, [["r", "wss://bad.example.com"]], at: Self.newer)))
        #expect(lists.ingest(try world.signed(10002, [["r", "wss://real.example.com"]], at: Self.old)))
        #expect(!lists.ingest(try world.bad(how, 10002, [["r", "wss://bad.example.com"]], at: Self.newer)))
        #expect(lists.cachedStrictWriteRelays(me) == ["wss://real.example.com"])
    }

    /// The planner, the grocery list and the inbox mover ask only these relays whether a record exists.
    @Test func anUncheckedSavedGeneralList_neverDecidesWhereToLook() async throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        world.save(["r": ["wss://bad.example.com"], "w": ["wss://bad.example.com"], "t": Self.newer] as [String: Any], "relaylist_\(me)")
        #expect(await RelayListRepository(lookup: world.reader).lookUpWriteRelays(me) == .noList)
        world.answers = false
        #expect(await RelayListRepository(lookup: world.reader).lookUpWriteRelays(me) == .failed)
        world.answers = true
        world.events = [try world.signed(10002, [["r", "wss://real.example.com"]], at: Self.old)]
        #expect(await RelayListRepository(lookup: world.reader).lookUpWriteRelays(me) == .found(["wss://real.example.com"]))
        // Checked now, also after a restart.
        world.answers = false
        #expect(await RelayListRepository(lookup: world.reader).lookUpWriteRelays(me) == .found(["wss://real.example.com"]))
    }

    // MARK: - Leaving

    /// A removed account mustn't get its waiting blocks or its marks back when it's added again.
    @Test func removingAnAccount_removesWhatWasWaiting() async throws {
        let world = try World(), me = world.me.pubkey
        defer { world.forget() }
        world.answers = false
        let mutes = try openMutes(world)
        mutes.blockUser(a, context: .profile)
        mutes.unbind()
        SafetyFilter.shared.install(.empty)
        CheckedMark.set(3, me, date: 5)
        NostrKey.deleteAccount(pubkey: me)
        let back = try openMutes(world)
        #expect(back.blockedPubkeys.isEmpty)
        back.unbind()
        let left = UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.contains(me) }
        #expect(left.isEmpty, "\(left)")
    }
}
