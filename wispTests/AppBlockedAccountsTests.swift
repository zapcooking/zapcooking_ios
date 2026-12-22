import Foundation
import Network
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

    @Test func whatThePhoneSavedOfTheirsIsRemovedAtSignIn() async {
        // A profile is the one kind the store still takes from a blocked author.
        let theirs = note(by: spam, kind: 0, tags: [], content: "{}")
        let other = note(by: cook, kind: 0, tags: [], content: "{}")
        _ = await EventStore.shared.persist([theirs, other])
        #expect(await EventStore.shared.eventsByIds([theirs.id, other.id]).count == 2)
        let pk = "app-block-\(UUID().uuidString)"
        let mutes = MuteRepository()
        mutes.bind(activePubkey: pk, privkey32: nil)
        defer { mutes.unbind(); forget(pk) }
        #expect(await eventually { await EventStore.shared.eventsByIds([theirs.id]).isEmpty })
        #expect(await EventStore.shared.eventsByIds([other.id]).count == 1)
        _ = await EventStore.shared.removeByAuthor(cook)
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

    init(answers: [String]) throws {
        self.answers = answers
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
                    for event in answers { send("[\"EVENT\",\"\(id)\",\(event)]", on: connection) }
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
