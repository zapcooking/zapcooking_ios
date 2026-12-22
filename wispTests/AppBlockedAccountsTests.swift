import Foundation
import Network
import ObjectBox
import Testing
@testable import wisp

/// Accounts the app blocks for everyone show on no screen, and never enter the member's own
/// mute list. All events are made up.
@Suite(.serialized)
@MainActor
struct AppBlockedAccountsTests {
    private let spam = MuteRepository.appBlockedPubkeys.sorted()[0]
    private let cook = String(repeating: "c", count: 64)

    private func note(by author: String, kind: Int = 1, tags: [[String]] = [["t", "foodstr"]],
                      content: String = "made-up food post") -> NostrEvent {
        NostrEvent(id: (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased(),
                   pubkey: author, kind: kind, createdAt: 1_000, tags: tags, content: content,
                   sig: String(repeating: "0", count: 128))
    }

    private func json(_ e: NostrEvent) -> String {
        let data = try! JSONSerialization.data(withJSONObject: [
            "id": e.id, "pubkey": e.pubkey, "kind": e.kind, "created_at": e.createdAt,
            "tags": e.tags, "content": e.content, "sig": e.sig,
        ])
        return String(decoding: data, as: UTF8.self)
    }

    private func repost(of inner: NostrEvent) -> NostrEvent {
        note(by: cook, kind: 6, tags: [["e", inner.id], ["p", inner.pubkey]], content: json(inner))
    }

    private func eventually(_ done: () async -> Bool) async -> Bool {
        for _ in 0..<500 {
            if await done() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func forget(_ pk: String) {
        for key in [MuteRepository.wordsKey(pk), MuteRepository.pubkeysKey(pk), MuteRepository.threadsKey(pk),
                    MuteRepository.updatedAtKey(pk), "relaylist_\(pk)"] {
            UserDefaults.standard.removeObject(forKey: key)
        }
        SafetyFilter.shared.install(.empty)
    }

    // MARK: - Screens

    @Test func allThreeAreBlocked_andTheTwoOnlyFoodOnlyAccountsAreNot() {
        let mutes = MuteRepository()
        #expect(MuteRepository.appBlockedPubkeys.count == 3)
        #expect(MuteRepository.appBlockedPubkeys.allSatisfy(mutes.isBlocked))
        let onlyFoodOnly = OnlyFoodFilter.blockedPubkeys.subtracting(MuteRepository.appBlockedPubkeys)
        #expect(onlyFoodOnly.count == 2)
        #expect(!onlyFoodOnly.contains(where: mutes.isBlocked))
        #expect(!mutes.isBlocked(cook))
    }

    /// Hashtag pages, search, quotes, profiles, trending, articles and videos all ask this filter.
    @Test func theSharedFilterDropsPostsPollsAndReposts_withNobodySignedIn() {
        SafetyFilter.shared.install(.empty)
        let filter = SafetyFilter.shared
        for context in [SafetyContext.feed, .notifications, .messages, .thread(rootId: "r")] {
            for author in MuteRepository.appBlockedPubkeys {
                #expect(filter.dropReason(event: note(by: author), context: context) == .blocked)
                #expect(filter.dropReason(event: note(by: author, kind: 1068), context: context) == .blocked)
                #expect(filter.dropReason(event: repost(of: note(by: author)), context: context) == .blocked)
            }
            #expect(!filter.shouldDrop(event: note(by: cook), context: context))
            #expect(!filter.shouldDrop(event: repost(of: note(by: cook)), context: context))
        }
        #expect(FreshPosts.isMuted(note(by: spam), by: filter.snapshot))
        #expect(!EventStore.survivesBlock(note(by: spam)))
        #expect(!EventStore.survivesBlock(repost(of: note(by: spam))))
    }

    @Test func aNameSavedBeforeTheBlockDoesntShow() {
        let saved = "profile_\(spam)"
        defer { for key in [saved, "profile_ts_\(spam)"] { UserDefaults.standard.removeObject(forKey: key) } }
        ProfileRepository.shared.updateFromEvent(note(by: spam, kind: 0, tags: [], content: #"{"name":"made-up"}"#))
        #expect(UserDefaults.standard.dictionary(forKey: saved) != nil)
        #expect(ProfileRepository.shared.get(spam) == nil)
    }

    @Test func theSignInScreenUsesNoneOfTheirPhotos() {
        func photos(_ author: String) -> [String] {
            FoodPhotoCache.extractImageUrls(from: ["pubkey": author, "content": "dinner https://x.example/a.jpg"])
        }
        #expect(photos(spam).isEmpty)
        #expect(photos(cook).count == 1)
    }

    /// Hidden, not deleted: the row stays on the phone, and nothing reads it back.
    @Test func whatThePhoneSavedOfTheirsStaysButIsHidden() async throws {
        let theirs = note(by: spam), reposted = repost(of: note(by: spam)), other = note(by: cook)
        let ids = [theirs.id, reposted.id, other.id]
        // Written as before the block: `persist` no longer takes them.
        let box = ObjectBoxSetup.store.box(for: EventEntity.self)
        try box.put([theirs, reposted, other].map(EventEntity.init(from:)))
        defer { for id in ids { _ = try? box.query { EventEntity.eventId == id }.build().remove() } }
        let pk = "app-block-\(UUID().uuidString)"
        let mutes = MuteRepository()
        mutes.bind(activePubkey: pk, privkey32: nil)
        defer { mutes.unbind(); forget(pk) }
        // Any clean-up at sign-in runs in the background: give it time to have happened.
        try await Task.sleep(for: .milliseconds(500))
        #expect(await EventStore.shared.eventsByIds(ids).map(\.id) == [other.id])
        for id in ids { #expect(try box.query { EventEntity.eventId == id }.build().count() == 1) }
    }

    // MARK: - Private messages saved before the block

    private func message(_ id: String, from sender: String, with participants: [String],
                         reactions: [DmReaction] = []) -> DmMessage {
        DmMessage(id: id, senderPubkey: sender, content: "made-up message", createdAt: 1_000, giftWrapId: "wrap-\(id)",
                  rumorId: "rumor-\(id)", replyToId: nil, participants: participants, reactions: reactions)
    }

    @Test func savedPrivateMessagesSkipThem() {
        let me = String(repeating: "a", count: 64)
        func like(_ who: String) -> DmReaction { DmReaction(authorPubkey: who, emoji: "+", timestamp: 1, emojiUrl: nil) }
        let dms = DmRepository()
        dms.applyHydration([
            ("theirs", message("1", from: spam, with: [spam])),
            ("group", message("2", from: cook, with: [cook, spam])),
            ("friend", message("3", from: cook, with: [cook], reactions: [like(spam), like(cook)])),
        ])
        #expect(dms.conversationList().map(\.conversationKey) == ["friend"])
        let shown = dms.conversations["friend"]![0]
        #expect(shown.reactions.map(\.authorPubkey) == [cook])
        // Saving the message again keeps what was on the phone.
        #expect(Set(dms.forSaving(shown).reactions.map(\.authorPubkey)) == [spam, cook])
        #expect(dms.isGiftWrapSeen("wrap-1"))
        #expect(!dms.addReaction(conversationKey: "friend", targetRumorId: "rumor-3", reaction: like(spam.uppercased())))
        #expect(dms.addReaction(conversationKey: "friend", targetRumorId: "rumor-3", reaction: like(me)))
    }

    @Test func aHiddenSavedMessageLeavesNoUnreadMark() {
        func unread(_ from: String) -> Bool {
            let dms = DmRepository()
            dms.bind(activePubkey: "app-block-unread-\(UUID().uuidString)")
            dms.applyHydration([("c", message("1", from: from, with: [from]))])
            return dms.hasUnread
        }
        #expect(!unread(spam))
        #expect(unread(cook))
    }

    @Test func savingAMessageAgainKeepsTheirSavedReaction() async throws {
        let owner = "app-block-save-\(UUID().uuidString)", me = String(repeating: "a", count: 64)
        let theirs = DmReaction(authorPubkey: spam, emoji: "+", timestamp: 1, emojiUrl: nil)
        let mine = DmReaction(authorPubkey: me, emoji: "+", timestamp: 2, emojiUrl: nil)
        let dms = DmRepository()
        dms.bind(activePubkey: owner)
        dms.applyHydration([("friend", message("4", from: cook, with: [cook], reactions: [theirs]))])
        #expect(dms.addReaction(conversationKey: "friend", targetRumorId: "rumor-4", reaction: mine))
        var saved: Set<String> = []
        _ = await eventually {
            saved = Set(await DmStore.shared.loadAll(ownerPubkey: owner).flatMap(\.msg.reactions).map(\.authorPubkey))
            return !saved.isEmpty
        }
        #expect(saved == [spam, me])
        await DmStore.shared.deleteAllForOwner(owner)
    }

    @Test func aNewGroupMessageFromSomeoneElseStaysOutWhenTheyAreInTheGroup() async throws {
        let sender = Schnorr.randomPrivkey(), mine = Schnorr.randomPrivkey()
        let me = Hex.encode(try Schnorr.xonlyPubkey(privkey32: mine))
        let wrap = try Nip17.createGiftWrap(
            senderPrivkey32: sender, senderPubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: sender)),
            recipientPubkey: me, message: "made-up group message", extraRumorTags: [["p", spam]], rumorCreatedAt: 1_000
        )
        let result = await DmGiftWrapIngestor.ingest(
            event: wrap, relayUrl: "", keypair: Keypair(privkey: Hex.encode(mine), pubkey: me)
        )
        #expect(result == nil)
        // Only set once the message was decrypted.
        #expect(DmRepository.shared.isGiftWrapSeen(wrap.id))
    }

    // MARK: - Recipe pages

    /// A full page is complete even when another relay is silent. One short is in doubt, and
    /// the whole feed is fetched again an hour later.
    @Test func aBlockedRecipeStillCountsTowardAFullPage() async throws {
        let page = (0..<10).map { note(by: $0 == 4 ? spam : cook, kind: 30023, tags: [["d", "made-up-\($0)"], ["t", "zapcooking"]]) }
        let big = try TestRelay(answers: page.map(json))
        defer { big.stop() }
        let suite = "app-block-\(UUID().uuidString)", defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        // Nothing listens on port 9, so that relay never answers and the page takes its full 12 seconds.
        let repo = RecipeRepository(relays: [await big.start(), "ws://127.0.0.1:9"],
                                    isMuted: { _ in false }, isReported: { _ in false },
                                    coverageDefaults: defaults, now: { 2_000_000 })
        repo.load(limit: 10)
        for _ in 0..<5 where !(repo.hasLoaded && !repo.isLoading) { _ = await eventually { repo.hasLoaded && !repo.isLoading } }
        let saved = try #require(defaults.data(forKey: RecipeFeedCoverage.key))
        let covered = try JSONDecoder().decode(RecipeFeedCoverage.self, from: saved)
        #expect(!covered.spans.isEmpty)
        #expect(covered.doubtedAt == nil)
    }

    /// The relays count a blocked recipe in the page they send. Left out of the count, a full
    /// page looks one short, and a much older recipe from another relay makes everything
    /// between them look fetched.
    @Test func aBlockedRecipeInAFullPageDoesntSkipOlderOnes() async throws {
        func recipe(_ n: Int, by author: String) -> NostrEvent {
            NostrEvent(id: String(format: "%064x", n + 1), pubkey: author, kind: 30023, createdAt: 1_000_000 - n,
                       tags: [["d", "made-up-\(n)"], ["title", "Made-up \(n)"], ["t", "zapcooking"]],
                       content: "## Ingredients\n\n- 1 egg\n\n## Directions\n\n1. Cook.\n",
                       sig: String(repeating: "0", count: 128))
        }
        let catalog = (0..<30).map { recipe($0, by: $0 == 4 ? spam : cook) }
        let old = recipe(500_000, by: cook)
        let big = try TestRelay(answers: [], pages: catalog.map { ($0.createdAt, json($0)) })
        let small = try TestRelay(answers: [], pages: [(old.createdAt, json(old))])
        defer { big.stop(); small.stop() }
        var saved: [NostrEvent] = []
        let repo = RecipeRepository(relays: [await big.start(), await small.start()],
                                    isMuted: { _ in false }, isReported: { _ in false },
                                    persist: { saved += $0 }, now: { 2_000_000 })
        repo.load(limit: 10)
        #expect(await eventually { repo.hasLoaded && !repo.isLoading })
        for _ in 0..<5 {
            repo.loadMore(limit: 10)
            #expect(await eventually { !repo.isLoading })
        }
        let genuine = Set((catalog + [old]).filter { $0.pubkey == cook }.map(\.id))
        #expect(Set(repo.recipes.map(\.id)) == genuine)
        #expect(Set(saved.map(\.id)) == genuine)
    }

    @Test func letterCaseInAKeyDoesntMatter() {
        SafetyFilter.shared.install(.empty)
        let other = spam.uppercased()
        #expect(MuteRepository().isBlocked(other))
        #expect(SafetyFilter.shared.dropReason(event: note(by: other), context: .feed) == .blocked)
        #expect(SafetyFilter.shared.dropReason(event: repost(of: note(by: other)), context: .feed) == .blocked)
        #expect(OnlyFoodFilter.live().decideKind1(note(by: other)) != .accept)
        #expect(FreshPosts.isMuted(note(by: other), by: SafetyFilter.shared.snapshot))
        #expect(!EventStore.survivesBlock(note(by: other)))
        #expect(!MuteRepository().isBlocked(cook.uppercased()))
    }

    // MARK: - Zaps and live streams

    /// A receipt signed by a wallet service, for 1,000 sats sent by `sender`.
    private func zap(from sender: String, _ tags: [[String]]) -> NostrEvent {
        // The reader takes the payment hash from the invoice, so each needs its own.
        let letters = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
        let hash = String((0..<51).map { _ in letters.randomElement()! }) + "q"
        let invoice = "lnbc10u1" + "qqqqqqq" + "pp5" + hash + String(repeating: "q", count: 110)
        let request = json(note(by: sender, kind: 9734, tags: [["poll_option", "0"]], content: "made-up zap message"))
        return note(by: String(repeating: "f", count: 64), kind: 9735,
                    tags: tags + [["bolt11", invoice], ["description", request]], content: "")
    }

    @Test func aZapFromThemIsntShownInAThread() {
        SafetyFilter.shared.install(.empty)
        let post = note(by: cook)
        let vm = ThreadViewModel(seedEventId: post.id, authorHint: nil, keypair: Keypair(privkey: "", pubkey: cook))
        vm.ingestEngagement([zap(from: spam, [["e", post.id]]), zap(from: spam.uppercased(), [["e", post.id]])])
        #expect((vm.engagement[post.id]?.zapCount ?? 0) == 0)
        #expect(EngagementRepository.shared.box(for: post.id).counts.zappers.isEmpty)
        vm.ingestEngagement([zap(from: cook, [["e", post.id]])])
        #expect(vm.engagement[post.id]?.zappers.map(\.pubkey) == [cook])
        #expect(vm.engagement[post.id]?.zapSats == 1000)
    }

    @Test func aZapFromThemOnTheMembersPostIsntCounted() throws {
        SafetyFilter.shared.install(.empty)
        let post = note(by: cook)
        let vm = NotificationsViewModel(keypair: try newAccount(), repo: NotificationRepository())
        vm.fanInZapReceiptToEngagement(zap(from: spam, [["e", post.id]]))
        #expect(EngagementRepository.shared.box(for: post.id).counts.zappers.isEmpty)
        vm.fanInZapReceiptToEngagement(zap(from: cook, [["e", post.id]]))
        #expect(EngagementRepository.shared.box(for: post.id).counts.zappers.map(\.pubkey) == [cook])
    }

    @Test func aZapVoteFromThemIsntCounted() {
        let poll = note(by: cook, kind: Nip69.kindZapPoll,
                        tags: [["poll_option", "0", "yes"], ["poll_option", "1", "no"]], content: "made-up zap poll")
        let votes = PollTallyRepository.shared
        // Puts the poll in the tally without opening a relay subscription.
        votes.applyOptimisticZapVote(pollEvent: poll, optionIndex: 1, voterPubkey: String(repeating: "d", count: 64), sats: 5, ts: 1)
        votes.ingestZapReceipt(zap(from: spam, [["e", poll.id]]))
        #expect(votes.tally(for: poll.id).totalSats == 5)
        votes.ingestZapReceipt(zap(from: cook, [["e", poll.id]]))
        #expect(votes.tally(for: poll.id).totalSats == 1005)
    }

    @Test func aZapFromThemIsntShownInLiveChat() {
        let live = LiveStreamRepository()
        live.addStreamZap(zap(from: spam, [["a", "s"]]), aTag: "s")
        live.addArchivedZaps([zap(from: spam, [["a", "s"]])], aTag: "s", announceFrom: 5_000)
        #expect(live.messages(for: "s").isEmpty)
        #expect((live.streamZapTotalsSats["s"] ?? 0) == 0)
        live.addStreamZap(zap(from: cook, [["a", "s"]]), aTag: "s")
        #expect(live.messages(for: "s").map(\.senderPubkey) == [cook])
    }

    /// A live stream signed by a streaming service, which names its host.
    private func stream(host: String, _ d: String) -> NostrEvent {
        NostrEvent(id: (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased(),
                   pubkey: String(repeating: "f", count: 64), kind: 30311, createdAt: Int(Date().timeIntervalSince1970),
                   tags: [["d", d], ["title", "made-up stream"], ["status", "live"],
                          ["streaming", "https://x.example/a.m3u8"], ["p", host, "", "Host"]],
                   content: "", sig: String(repeating: "0", count: 128))
    }

    @Test func aLiveStreamTheyHostIsntListed_andDoesntGetPastTheRelayConnection() async throws {
        let live = LiveStreamRepository()
        let ok = stream(host: cook, "ok")
        let all = [stream(host: spam, "a"), stream(host: spam.uppercased(), "b"), ok]
        all.forEach(live.addActivity)
        #expect(live.streams.values.map(\.activity.dTag) == ["ok"])

        let relay = try TestRelay(answers: all.map(json))
        let url = await relay.start()
        defer { relay.stop() }
        let got = await RelayPool.query(relays: [url], filter: NostrFilter(kinds: [30311], limit: 10), timeout: 5)
        #expect(got.map(\.id) == [ok.id])
    }

    // MARK: - Relay connection

    @Test func nothingOfTheirsGetsPastTheRelayConnection() async throws {
        let ok = note(by: cook)
        let relay = try TestRelay(answers: MuteRepository.appBlockedPubkeys.flatMap {
            [json(note(by: $0)), json(note(by: $0, kind: 0, content: "{}"))]
        } + [json(ok)])
        let url = await relay.start()
        defer { relay.stop() }
        let got = await RelayPool.query(relays: [url], filter: NostrFilter(kinds: [0, 1], limit: 10), timeout: 5)
        #expect(got.map(\.id) == [ok.id])
    }

    // MARK: - The member's own list

    @Test func theMembersPublishedListAndSafetySettingsNeverHoldThem() async throws {
        let relay = try TestRelay(answers: [])
        let url = await relay.start()
        defer { relay.stop() }
        let me = try newAccount()
        UserDefaults.standard.set(["r": [url], "w": [url], "t": 1], forKey: "relaylist_\(me.pubkey)")
        let mutes = MuteRepository()
        mutes.bind(activePubkey: me.pubkey, privkey32: nil, keypair: me)
        defer { mutes.unbind(); forget(me.pubkey) }
        #expect(mutes.isBlocked(spam))
        #expect(mutes.blockedPubkeys.isEmpty)

        mutes.blockUser(cook, context: .profile)
        #expect(await eventually { !relay.published.isEmpty })
        let sent = try #require(relay.published.first)
        #expect(sent.kind == Nip51Mute.kindMuteList && sent.tags.isEmpty)
        #expect(try await Nip51Mute.decryptAndParse(event: sent, keypair: me).pubkeys == [cook])
        #expect(UserDefaults.standard.stringArray(forKey: MuteRepository.pubkeysKey(me.pubkey)) == [cook])

        let restarted = MuteRepository()
        restarted.bind(activePubkey: me.pubkey, privkey32: nil)
        defer { restarted.unbind() }
        #expect(restarted.blockedPubkeys == [cook])
        #expect(restarted.isBlocked(spam))
    }

    private func newAccount() throws -> Keypair {
        let priv = Schnorr.randomPrivkey()
        return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
    }
}

/// Answers every request with the same events, and keeps what is published to it.
private nonisolated final class TestRelay: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test-relay")
    private let lock = NSLock()
    private var connections: [NWConnection] = []
    private var events: [NostrEvent] = []
    private let answers: [String]
    private let pages: [(createdAt: Int, json: String)]

    /// With `pages`, newest first, each request also gets what its `until` and `limit` allow.
    init(answers: [String], pages: [(createdAt: Int, json: String)] = []) throws {
        self.answers = answers
        self.pages = pages
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [self] connection in
            lock.withLock { connections.append(connection) }
            connection.start(queue: queue)
            receive(on: connection)
        }
    }

    var published: [NostrEvent] { lock.withLock { events } }

    func start() async -> String {
        await withCheckedContinuation { done in
            listener.stateUpdateHandler = { [listener] state in
                if case .ready = state {
                    listener.stateUpdateHandler = nil
                    done.resume(returning: "ws://127.0.0.1:\(listener.port!.rawValue)")
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener.cancel()
        lock.withLock { connections }.forEach { $0.cancel() }
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [self] data, _, _, error in
            guard error == nil, let data else { return }
            if let frame = try? JSONSerialization.jsonObject(with: data) as? [Any], frame.count > 1 {
                if frame[0] as? String == "REQ", let id = frame[1] as? String {
                    let filter = frame.count > 2 ? frame[2] as? [String: Any] : nil
                    let until = filter?["until"] as? Int ?? .max, limit = filter?["limit"] as? Int ?? .max
                    let page = pages.filter { $0.createdAt <= until }.prefix(limit).map(\.json)
                    for event in answers + page { send("[\"EVENT\",\"\(id)\",\(event)]", on: connection) }
                    send("[\"EOSE\",\"\(id)\"]", on: connection)
                } else if frame[0] as? String == "EVENT", let raw = frame[1] as? [String: Any],
                          let event = NostrEvent(json: raw) {
                    lock.withLock { events.append(event) }
                    send("[\"OK\",\"\(event.id)\",true,\"\"]", on: connection)
                }
            }
            receive(on: connection)
        }
    }

    private func send(_ text: String, on connection: NWConnection) {
        let context = NWConnection.ContentContext(identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)])
        connection.send(content: Data(text.utf8), contentContext: context, completion: .idempotent)
    }
}
