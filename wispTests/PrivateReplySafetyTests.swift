import Foundation
import Network
import Testing
@testable import wisp

/// Nothing about a private reply goes out publicly: not its text, not its id. Every account
/// and post is made up, and nothing reaches a real relay: what would be sent is caught by
/// `RelayPool.publishProbe`, and requests go to a relay on this machine.
@Suite(.serialized)
@MainActor
struct PrivateReplySafetyTests {

    // MARK: Made-up accounts and posts

    @MainActor
    final class Phone {
        let me = Phone.account(), other = Phone.account(), second = Phone.account()
        var sent: [NostrEvent] = []
        var accepts = true
        /// No relay accepts what is addressed to these accounts.
        var refusedFor: Set<String> = []
        /// Runs while a gift wrap is on its way out, with the account it is for.
        var whileSending: ((String) -> Void)?
        let host = "\(UUID().uuidString.lowercased()).relay.test"
        var relay: String { "wss://\(host)" }
        /// Relays that accept nothing any more, and where each gift wrap went.
        var closed: Set<String> = []
        var sentTo: [[String]] = []
        /// What the relays that are asked for lists have. Only `answering` of them answer.
        var published: [NostrEvent] = []
        var answering = Int.max
        /// Whose lists were looked up there, and which.
        var lookups: [String] = []
        /// Runs while they are looked up.
        var whileLookingUp: (() -> Void)?
        private var lookupIds: Set<String> = []
        private let lookupBefore = RelayListRepository.shared.lookup

        init() {
            answerLookups()
            for account in [me, other, second] { knowRelays(of: account) }
            PrivateInteractionStore.shared.bind(activePubkey: me.pubkey)
            PublishProbes.add(host) { [unowned self] event, relays in
                guard relays.contains(where: { $0.contains(self.host) }) else { return nil }
                sent.append(event)
                sentTo.append(relays)
                if let person = event.tags.first(where: { $0.first == "p" })?[1] { whileSending?(person) }
                let isRefused = event.tags.contains { $0.count >= 2 && $0[0] == "p" && refusedFor.contains($0[1]) }
                return accepts && !isRefused ? relays.filter { !closed.contains($0) } : []
            }
        }

        /// Lists of these accounts are never looked up on a real relay.
        private func answerLookups() {
            let live = RelayReadTransport.live, mine = Set([me, other, second].map(\.pubkey))
            RelayListRepository.shared.lookup.reader.transport = RelayReadTransport(
                subscribe: { [unowned self] id, relays, filters, sink in
                    guard filters.allSatisfy({ $0.authors.map(mine.isSuperset) == true }) else {
                        return await live.subscribe(id, relays, filters, sink)
                    }
                    lookupIds.insert(id)
                    whileLookingUp?()
                    for filter in filters { lookups.append("\(filter.kinds?.first ?? 0) \(filter.authors?.first ?? "")") }
                    for (index, relay) in relays.enumerated() {
                        guard index < answering else { sink.onClosed(relay, "error: try later"); continue }
                        for event in published where filters.contains(where: {
                            $0.kinds?.contains(event.kind) == true && $0.authors?.contains(event.pubkey) == true
                        }) { sink.onEvent(event, relay) }
                        sink.onEose(relay)
                    }
                },
                connected: { [unowned self] id in
                    lookupIds.contains(id) ? Set(RelayListRepository.shared.lookup.counted) : await live.connected(id)
                },
                unsubscribe: { [unowned self] id in
                    if lookupIds.remove(id) == nil { await live.unsubscribe(id) }
                }
            )
        }

        static func account() -> Keypair {
            let key = Schnorr.randomPrivkey()
            return Keypair(privkey: Hex.encode(key), pubkey: (try? Schnorr.xonlyPubkey(privkey32: key)).map(Hex.encode) ?? "")
        }

        /// So nothing is looked up on a real relay. Signed: a list without a valid signature isn't kept.
        private func knowRelays(of account: Keypair) {
            func list(_ kind: Int, _ tag: String) -> NostrEvent? {
                try? NostrEvent.sign(privkey32: Hex.decode(account.privkey) ?? Data(), pubkey: account.pubkey, kind: kind,
                                     createdAt: 1, tags: [[tag, relay]], content: "")
            }
            #expect(list(10002, "r").map { RelayListRepository.shared.ingest($0) } == true)
            #expect(list(Nip51Lists.kindDmRelays, "relay").map { RelayListRepository.shared.ingestDm($0) } == true)
            UserDefaults.standard.set(["\(relay)\t\(account.pubkey)"], forKey: "relay_scoreboard_v1_\(account.pubkey)")
        }

        static func list(of account: Keypair, _ relays: [String], at date: Int, kind: Int = Nip51Lists.kindDmRelays, tag: String = "relay", marker: String? = nil) throws -> NostrEvent {
            try NostrEvent.sign(privkey32: Hex.decode(account.privkey) ?? Data(), pubkey: account.pubkey, kind: kind, createdAt: date,
                                tags: relays.map { [tag, $0] + (marker.map { [$0] } ?? []) }, content: "")
        }

        /// What is saved about an account's message relays. `ago`: seconds since they were looked up.
        /// Nil: saved by an older version, which didn't write that down.
        func saveList(of account: Keypair, _ relays: [String], at date: Int, ago: Int?) {
            var saved: [String: Any] = ["relays": relays, "t": date]
            saved["c"] = ago.map { NostrClock.now() - $0 }
            UserDefaults.standard.set(saved, forKey: "peer_dm_relays_\(account.pubkey)")
        }

        /// They have no message relays, and this is their ordinary list. `ago` as above.
        func saveOrdinaryList(of account: Keypair, _ relays: [String], at date: Int, ago: Int?, marker: String? = nil) throws {
            saveList(of: account, [], at: 0, ago: 60)
            #expect(RelayListRepository.shared.ingest(try Phone.list(of: account, relays, at: date, kind: 10002, tag: "r", marker: marker)))
            var saved = UserDefaults.standard.dictionary(forKey: "relaylist_\(account.pubkey)") ?? [:]
            saved["c"] = ago.map { NostrClock.now() - $0 }
            UserDefaults.standard.set(saved, forKey: "relaylist_\(account.pubkey)")
        }

        func forgetList(of account: Keypair) {
            UserDefaults.standard.removeObject(forKey: "peer_dm_relays_\(account.pubkey)")
        }

        /// Its lists are known, and name no relay.
        func forgetRelays(of account: Keypair) {
            for kind in [10002, Nip51Lists.kindDmRelays] {
                guard let empty = try? NostrEvent.sign(
                    privkey32: Hex.decode(account.privkey) ?? Data(), pubkey: account.pubkey, kind: kind, createdAt: 2, tags: [], content: ""
                ) else { continue }
                #expect(kind == 10002 ? RelayListRepository.shared.ingest(empty) : RelayListRepository.shared.ingestDm(empty))
            }
        }

        /// So the own copies have somewhere to go.
        func knowOwnInbox() {
            RelaySettingsRepository.shared.ensureLoaded(pubkey: me.pubkey)
            RelaySettingsRepository.shared.useDmRelayHere(relay, pubkey: me.pubkey)
        }

        func close() async {
            PublishProbes.remove(host)
            RelayListRepository.shared.lookup = lookupBefore
            for account in [me, other, second] {
                for key in ["relaylist_", "peer_dm_relays_", "relay_scoreboard_v1_", "note_lists_", "note_lists_changes_", "relay_settings_dm_", "private_event_ids_", "dm_refused_wraps_", "dm_latest_wrap_ts_",
                            "notif_self_eventids_", "notif_self_event_ts_"] {
                    UserDefaults.standard.removeObject(forKey: key + account.pubkey)
                }
                await EventStore.shared.removeByAuthor(account.pubkey)
                await DmStore.shared.deleteAllForOwner(account.pubkey)
            }
        }

        func note(by author: Keypair) throws -> NostrEvent {
            try NostrEvent.sign(privkey32: Hex.decode(author.privkey) ?? Data(), pubkey: author.pubkey, kind: 1,
                                createdAt: NostrClock.now() - 60, tags: [], content: "dinner \(UUID().uuidString)")
        }

        func rumor(by author: Keypair, answering parent: NostrEvent) -> NostrEvent {
            rumor(by: author, tags: [["e", parent.id, "", "reply"], ["p", parent.pubkey]])
        }

        func rumor(by author: Keypair, tags: [[String]]) -> NostrEvent {
            let text = "secret \(UUID().uuidString)"
            let at = NostrClock.now() - 30
            return NostrEvent(
                id: NostrEvent.computeId(pubkey: author.pubkey, createdAt: at, kind: 1, tags: tags, content: text),
                pubkey: author.pubkey, kind: 1, createdAt: at, tags: tags, content: text, sig: ""
            )
        }

        /// Saved, with no mark: what another account, or a restart, finds.
        func savedPrivateReply(by author: Keypair) async throws -> NostrEvent {
            let reply = rumor(by: author, answering: try note(by: me))
            await EventStore.shared.persist([reply])
            #expect(!PrivateInteractionStore.shared.contains(reply.id))
            return reply
        }
    }

    func withPhone(_ test: (Phone) async throws -> Void) async throws {
        try #require(ObjectBoxSetup.store != nil, "hosted store not set up")
        let phone = Phone()
        do { try await test(phone) } catch { await phone.close(); throw error }
        await phone.close()
    }

    func eventually(_ done: () -> Bool) async -> Bool {
        for _ in 0..<200 {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(20))
        }
        return false
    }

    // MARK: The mark

    @Test func theMark_holdsForEveryAccount_andAfterARestart() throws {
        let name = "private-reply-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let first = PrivateInteractionStore(defaults: defaults)
        first.bind(activePubkey: "a")
        first.markPrivate("one", for: "a")
        first.bind(activePubkey: "b")
        #expect(first.contains("one"))
        first.markPrivate("two", for: "b")

        let restarted = PrivateInteractionStore(defaults: defaults)
        restarted.bind(activePubkey: "c")
        #expect(restarted.contains("one") && restarted.contains("two"))
        #expect(defaults.stringArray(forKey: "private_event_ids_a") == ["one"])
        #expect(defaults.stringArray(forKey: "private_event_ids_b") == ["two"])
    }

    @Test func aSavedPostWithoutASignature_isPrivate() async throws {
        try await withPhone { phone in
            let reply = try await phone.savedPrivateReply(by: phone.other)
            let signed = try phone.note(by: phone.other)
            await EventStore.shared.persist([signed])
            #expect(await !PrivateInteractionStore.shared.isPrivate(signed.id))
            // A draft's or a thread's stand-in is never saved, so it isn't one.
            let standIn = NostrEvent(id: Hex.encode(Schnorr.randomPrivkey()), pubkey: phone.other.pubkey, kind: 1,
                                     createdAt: 0, tags: [], content: "", sig: "")
            #expect(await !PrivateInteractionStore.shared.isPrivate(standIn.id))

            let fresh = PrivateInteractionStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
            await fresh.readSavedPosts()
            #expect(fresh.contains(reply.id))
            #expect(!fresh.contains(signed.id))
            #expect(await PrivateInteractionStore.shared.isPrivate(reply.id))
        }
    }

    // MARK: Whose it is

    /// What an account finds on this phone after opening the app or switching to it.
    private func shown(_ post: NostrEvent, to account: Keypair) async -> Bool {
        PrivateInteractionStore.shared.bind(activePubkey: account.pubkey)
        return await EventStore.shared.eventsByIds([post.id]).map(\.id) == [post.id]
    }

    private func arrive(_ post: NostrEvent, for account: Keypair) async {
        await PrivateInteractionRouter.handleRumor(
            rumor: Rumor(pubkey: post.pubkey, createdAt: post.createdAt, kind: post.kind, content: post.content, tags: post.tags, id: post.id),
            giftWrap: post, relayUrl: "", keypair: account
        )
        await EventPersistQueue.shared.flush()
    }

    @Test func aPrivateReply_isShownOnlyToTheAccountsThatSentOrReceivedIt() async throws {
        try await withPhone { phone in
            let received = phone.rumor(by: phone.other, answering: try phone.note(by: phone.me))
            await arrive(received, for: phone.me)
            #expect(await shown(received, to: phone.me))
            #expect(await !shown(received, to: phone.second))
            #expect(await shown(received, to: phone.other), "its author, if that account is here too")

            // Checking it before sending something must not make it the open account's.
            PrivateInteractionStore.shared.bind(activePubkey: phone.second.pubkey)
            #expect(await PrivateInteractionStore.shared.isPrivate(received.id))
            #expect(await !shown(received, to: phone.second))
            #expect(await shown(received, to: phone.me), "after switching back")

            // A public post is for everyone.
            let open = try phone.note(by: phone.other)
            await EventStore.shared.persist([open])
            #expect(await shown(open, to: phone.second))
        }
    }

    /// Saved before an account was kept with it, or by one that logged out since.
    @Test func oneWithoutAnAccount_staysHidden_untilAnInboxDeliversIt() async throws {
        try await withPhone { phone in
            let reply = try await phone.savedPrivateReply(by: phone.other)
            #expect(await !shown(reply, to: phone.me))
            #expect(await !shown(reply, to: phone.second))
            #expect(await EventStore.shared.isUnsignedPost(reply.id), "hidden, not deleted")
            #expect(await PrivateInteractionStore.shared.isPrivate(reply.id), "and still never sent")

            await arrive(reply, for: phone.second)
            #expect(await shown(reply, to: phone.second))
            #expect(await !shown(reply, to: phone.me))
        }
    }

    /// Two accounts here got the same reply, and one was on its way during a switch.
    @Test func oneThatArrivesForAnotherAccount_isKeptForThatOne() async throws {
        try await withPhone { phone in
            let post = try phone.note(by: phone.me)
            let reply = phone.rumor(by: phone.other, answering: post)
            PrivateInteractionStore.shared.bind(activePubkey: phone.second.pubkey)
            let thread = ThreadViewModel(seedEventId: post.id, authorHint: phone.me.pubkey, keypair: phone.second)
            thread.insertStructural(post)
            @MainActor func isInTheThread(_ id: String? = nil) -> Bool {
                thread.rebuildSlices()
                return thread.nestedReplies.contains { $0.id == id ?? reply.id }
            }
            await arrive(reply, for: phone.me)
            #expect(!isInTheThread())
            // The composer can send from an account that isn't the open one.
            NotificationCenter.default.post(name: .nostrEventPublished, object: nil, userInfo: ["event": reply, "isPrivate": true])
            // The thread takes them in order, a moment later: a public one after it tells when.
            let next = try NostrEvent.sign(privkey32: Hex.decode(phone.other.privkey) ?? Data(), pubkey: phone.other.pubkey, kind: 1,
                                           createdAt: NostrClock.now(), tags: reply.tags, content: "public \(UUID().uuidString)")
            NotificationCenter.default.post(name: .nostrEventPublished, object: nil, userInfo: ["event": next])
            #expect(await eventually { isInTheThread(next.id) })
            #expect(!isInTheThread())
            #expect(await !shown(reply, to: phone.second))
            #expect(await shown(reply, to: phone.me))

            PrivateInteractionStore.shared.bind(activePubkey: phone.second.pubkey)
            await arrive(reply, for: phone.second)
            #expect(isInTheThread())
            #expect(await shown(reply, to: phone.second))
            #expect(await shown(reply, to: phone.me))
        }
    }

    /// Opened by the time that one is on screen.
    @Test func oneThatArrivesForAnotherAccount_isNotInItsNotifications() async throws {
        try await withPhone { phone in
            let notifications = NotificationRepository.shared
            let post = try phone.note(by: phone.second)
            func answer(_ tags: [[String]]) -> NostrEvent {
                let text = "secret \(UUID().uuidString)", at = NostrClock.now()
                return NostrEvent(
                    id: NostrEvent.computeId(pubkey: phone.other.pubkey, createdAt: at, kind: 1, tags: tags, content: text),
                    pubkey: phone.other.pubkey, kind: 1, createdAt: at, tags: tags, content: text, sig: ""
                )
            }
            let both = [["p", phone.me.pubkey], ["p", phone.second.pubkey]]
            for reply in [answer(both), answer([["e", post.id, "", "reply"]] + both)] {
                PrivateInteractionStore.shared.bind(activePubkey: phone.second.pubkey)
                notifications.bind(activePubkey: phone.second.pubkey)
                notifications.learnSelfEvent(id: post.id, createdAt: post.createdAt, owner: phone.second.pubkey)
                await arrive(reply, for: phone.me)
                #expect(!notifications.flatItems.contains { $0.id == reply.id })
                #expect(notifications.event(forId: reply.id) == nil)

                // The same one in its own inbox is for it.
                await arrive(reply, for: phone.second)
                #expect(notifications.flatItems.contains { $0.id == reply.id })
            }
            // And the account it was for has it too, once it's open.
            let mine = answer(both)
            await arrive(mine, for: phone.me)
            PrivateInteractionStore.shared.bind(activePubkey: phone.me.pubkey)
            notifications.bind(activePubkey: phone.me.pubkey)
            await arrive(mine, for: phone.me)
            #expect(notifications.flatItems.contains { $0.id == mine.id })
        }
    }

    @Test func aPrivateReaction_countsOnlyForTheAccountsItIsFor() async throws {
        try await withPhone { phone in
            let post = try phone.note(by: phone.me), at = NostrClock.now()
            let tags = [["e", post.id], ["p", phone.me.pubkey], ["k", "1"]]
            let reaction = NostrEvent(
                id: NostrEvent.computeId(pubkey: phone.other.pubkey, createdAt: at, kind: Nip25.kindReaction, tags: tags, content: "🍲"),
                pubkey: phone.other.pubkey, kind: Nip25.kindReaction, createdAt: at, tags: tags, content: "🍲", sig: ""
            )
            @MainActor func isCounted() -> Bool {
                EngagementRepository.shared.box(for: post.id).counts.reactors.contains { $0.pubkey == phone.other.pubkey }
            }
            PrivateInteractionStore.shared.bind(activePubkey: phone.second.pubkey)
            await arrive(reaction, for: phone.me)
            #expect(!isCounted(), "another account is open")
            #expect(await EventStore.shared.loadEngagement(forTargetIds: [post.id]).isEmpty)

            PrivateInteractionStore.shared.bind(activePubkey: phone.me.pubkey)
            #expect(await EventStore.shared.loadEngagement(forTargetIds: [post.id]).map(\.id) == [reaction.id])
            await arrive(reaction, for: phone.me)
            #expect(isCounted())
        }
    }

    /// The cache of quoted posts stays when the member switches.
    // MARK: Private answers to comments

    /// A public comment on someone else's post.
    private func openComment(_ phone: Phone, by author: Keypair, on root: NostrEvent? = nil) throws -> NostrEvent {
        let post = root?.id ?? Hex.encode(Schnorr.randomPrivkey()), writer = root?.pubkey ?? phone.second.pubkey
        return try NostrEvent.sign(
            privkey32: Hex.decode(author.privkey) ?? Data(), pubkey: author.pubkey, kind: Nip22.kindComment, createdAt: NostrClock.now() - 60,
            tags: [["E", post, "", writer], ["K", "1"], ["P", writer], ["e", post, "", writer], ["k", "1"], ["p", writer]],
            content: "dinner \(UUID().uuidString)"
        )
    }

    /// As another phone sends it: a comment too, with the id of that kind.
    private func privateComment(by author: Keypair, answering parent: NostrEvent, kind: Int = Nip22.kindComment) -> NostrEvent {
        let tags = Nip22.buildReplyTags(to: parent) ?? [], text = "secret \(UUID().uuidString)", at = NostrClock.now() - 30
        return NostrEvent(id: NostrEvent.computeId(pubkey: author.pubkey, createdAt: at, kind: kind, tags: tags, content: text),
                          pubkey: author.pubkey, kind: kind, createdAt: at, tags: tags, content: text, sig: "")
    }

    /// `isMine`: written on the member's other phone.
    @Test(arguments: [false, true])
    func aPrivateComment_isUnderTheCommentItAnswers(isMine: Bool) async throws {
        try await withPhone { phone in
            let notifications = NotificationRepository.shared
            notifications.bind(activePubkey: phone.me.pubkey)
            let post = try openComment(phone, by: isMine ? phone.other : phone.me)
            if !isMine { notifications.learnSelfEvent(id: post.id, createdAt: post.createdAt, owner: phone.me.pubkey) }
            let thread = ThreadViewModel(seedEventId: post.id, authorHint: post.pubkey, keypair: phone.me)
            thread.insertStructural(post)
            let answer = privateComment(by: isMine ? phone.me : phone.other, answering: post)
            await arrive(answer, for: phone.me)
            #expect(await eventually {
                thread.rebuildSlices()
                return thread.nestedReplies.contains { $0.id == answer.id }
            })
            #expect(PrivateInteractionStore.shared.contains(answer.id))
            let saved = await EventStore.shared.eventsByIds([answer.id])
            #expect(saved.map(\.kind) == [Nip22.kindComment] && saved.first?.content == answer.content)
            #expect(await EventStore.shared.loadThreadCache(rootId: post.id).contains { $0.id == answer.id }, "also after a restart")

            let told = notifications.flatItems.first { $0.id == answer.id }
            #expect(isMine ? told == nil : told?.kind == .reply && told?.referencedEventId == post.id && told?.isPrivate == true)
        }
    }

    /// The start of the thread is an article or a web page, which a comment on a comment names but
    /// an answer to it doesn't. `isMine`: written here, as this version saves it.
    @Test(arguments: [["A", "30023:\(String(repeating: "a", count: 64)):soup"], ["I", "https://soup.example.com"]], [false, true])
    func anAnswerToACommentOnAComment_isThereAfterARestart(start: [String], isMine: Bool) async throws {
        try await withPhone { phone in
            func comment(on parent: String, by author: Keypair, of person: String, at age: Int) throws -> NostrEvent {
                try NostrEvent.sign(
                    privkey32: Hex.decode(author.privkey) ?? Data(), pubkey: author.pubkey, kind: Nip22.kindComment, createdAt: NostrClock.now() - age,
                    tags: [start, ["K", start[0] == "A" ? "30023" : "web"], ["e", parent], ["k", "1111"], ["p", person]], content: "dinner \(UUID().uuidString)")
            }
            let first = Hex.encode(Schnorr.randomPrivkey())
            let mine = isMine ? phone.me : phone.other, theirs = isMine ? phone.other : phone.me
            let post = try comment(on: first, by: theirs, of: phone.second.pubkey, at: 60)
            let elsewhere = try comment(on: first, by: theirs, of: phone.second.pubkey, at: 50)
            await EventStore.shared.persist([post, elsewhere])
            let answer = privateComment(by: mine, answering: post, kind: isMine ? 1 : Nip22.kindComment)
            let back = phone.rumor(by: theirs, answering: answer)
            let other = privateComment(by: mine, answering: elsewhere)
            // Another thread, which isn't open.
            let unrelated = privateComment(by: mine, answering: try openComment(phone, by: theirs))
            let below = phone.rumor(by: theirs, answering: unrelated)
            for one in [answer, back, other, unrelated, below] { await arrive(one, for: phone.me) }

            @MainActor func opened() async -> [String] {
                let thread = ThreadViewModel(seedEventId: post.id, authorHint: post.pubkey, keypair: phone.me)
                await thread.seedFromCache()
                thread.rebuildSlices()
                return thread.nestedReplies.map(\.id)
            }
            // The comment above both isn't here, so what answers the other one comes last, by itself.
            // `buildNestedReplies` does that with public answers too.
            #expect(await opened() == [answer.id, back.id, other.id])
            // Not for another account on this phone.
            PrivateInteractionStore.shared.bind(activePubkey: phone.second.pubkey)
            #expect(await opened().isEmpty)
        }
    }

    /// A private answer can be shown under another post than the one it answers.
    @Test func replyingTo_namesWhoAPrivateAnswerWentTo() async throws {
        try await withPhone { phone in
            // The comments these answer aren't here, so the answers are shown under the post itself.
            let post = try phone.note(by: phone.other)
            let theirs = try openComment(phone, by: phone.second, on: post), own = try openComment(phone, by: phone.me, on: post)
            let toSecond = privateComment(by: phone.me, answering: theirs, kind: 1)
            let again = privateComment(by: phone.me, answering: try #require(Nip22.asComment(toSecond)), kind: 1)
            let toMe = privateComment(by: phone.other, answering: own)
            // Neither its tags nor a post that is here say who it went to.
            let missing = try phone.note(by: phone.second)
            let unknown = phone.rumor(by: phone.me, tags: [["e", post.id, "", "root"], ["e", missing.id, "", "reply"], ["p", missing.pubkey]])
            // Its tags don't, and the post does.
            let known = try openComment(phone, by: phone.second, on: post), untagged = phone.rumor(by: phone.me, answering: known)
            let open = try openComment(phone, by: phone.second, on: post)
            await EventStore.shared.persist([toSecond])
            let thread = ThreadViewModel(seedEventId: post.id, authorHint: post.pubkey, keypair: phone.me)
            for one in [toSecond, again, toMe, unknown, untagged] { PrivateInteractionStore.shared.markPrivate(one.id, for: phone.me.pubkey) }
            for one in [post, toSecond, again, toMe, unknown, known, untagged, open] { thread.insertStructural(one) }
            thread.rebuildSlices()
            @MainActor func named(_ reply: NostrEvent) -> String? {
                thread.nestedReplies.first { $0.id == reply.id }.flatMap { thread.answeredPerson(of: $0.row, under: post) }
            }
            #expect([toSecond, again, toMe, unknown, untagged, open].allSatisfy { one in thread.nestedReplies.contains { $0.id == one.id } })
            #expect(await eventually { named(untagged) != nil && named(again) != nil })
            #expect(named(toSecond) == phone.second.pubkey)
            #expect(named(again) == phone.second.pubkey, "an answer to the own one goes to that person too")
            #expect(named(untagged) == phone.second.pubkey)
            #expect(named(toMe) == phone.me.pubkey)
            #expect(named(unknown) == nil, "no name is better than a wrong one")
            #expect(named(open) == phone.other.pubkey, "a public answer as before")
        }
    }

    @Test func aPrivateComment_isShownNowhereElse_andNeverGoesOut() async throws {
        try await withPhone { phone in
            let answer = privateComment(by: phone.other, answering: try openComment(phone, by: phone.me))
            // Saved, with no mark: what a restart may find.
            await EventStore.shared.persist([answer])
            #expect(!PrivateInteractionStore.shared.contains(answer.id))
            #expect(await !shown(answer, to: phone.second))
            let restarted = PrivateInteractionStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
            await restarted.readSavedPosts()
            #expect(restarted.contains(answer.id))
            #expect(await PrivateInteractionStore.shared.isPrivate(answer.id))

            await arrive(answer, for: phone.me)
            #expect(await shown(answer, to: phone.me))
            let feed = await EventStore.shared.seedCache(excludingEventIds: PrivateInteractionStore.shared.privateEventIds)
            #expect(!feed.contains { $0.id == answer.id })
            #expect(!FeedViewModel.isFeedRenderable(answer, includeReplies: true))
            await #expect(throws: RepostSender.SendError.privatePost) { try await RepostSender.shared.repost(answer, keypair: phone.me) }
            await #expect(throws: PostBroadcaster.SendError.privatePost) { try await PostBroadcaster.broadcast(answer, from: phone.me.pubkey) }
            #expect(await RelayPool.publish(event: answer, to: [phone.relay]).isEmpty)
            let quote = ComposeViewModel(keypair: phone.me, mode: .quote(answer))
            quote.content = "look"
            quote.publishNow()
            #expect(await eventually { quote.lastError == ComposeViewModel.privateQuoteMessage })
            #expect(phone.sent.isEmpty)
            #expect(NostrFilter(kinds: [1111], capitalETags: [answer.id]).withoutPrivatePosts() == nil)
        }
    }

    @Test func aPrivateComment_ofABlockedAuthor_orDeletedHere_isNotSaved() async throws {
        try await withPhone { phone in
            let post = try openComment(phone, by: phone.me), answer = privateComment(by: phone.other, answering: post)
            let before = SafetyFilter.shared.snapshot
            SafetyFilter.shared.install(SafetyFilterSnapshot(
                mutedWords: [], blockedPubkeys: [phone.other.pubkey], mutedThreads: [], wotEnabled: false, qualifiedNetwork: [], userPubkey: phone.me.pubkey
            ))
            await arrive(answer, for: phone.me)
            SafetyFilter.shared.install(before)
            #expect(await !EventStore.shared.isUnsignedPost(answer.id) && !PrivateInteractionStore.shared.contains(answer.id))

            let mine = privateComment(by: phone.me, answering: post)
            await arrive(mine, for: phone.me)
            #expect(await EventStore.shared.isUnsignedPost(mine.id))
            try await DeletionSender.shared.delete(mine, keypair: phone.me)
            await arrive(mine, for: phone.me)
            #expect(await !EventStore.shared.isUnsignedPost(mine.id))
            #expect(phone.sent.isEmpty)
        }
    }

    /// Nothing else that comes in a gift wrap becomes a post.
    @Test(arguments: [0, 6, 1110, 1112, 30023])
    func anotherKind_isNotTakenAsAPost(kind: Int) async throws {
        try await withPhone { phone in
            let post = privateComment(by: phone.other, answering: try openComment(phone, by: phone.me), kind: kind)
            await arrive(post, for: phone.me)
            #expect(await EventStore.shared.eventsByIds([post.id]).isEmpty)
            #expect(!PrivateInteractionStore.shared.contains(post.id))
        }
    }

    /// A feed that reads the saved posts in between would show it.
    @Test func thePrivateMark_comesBeforeSaving() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let router = try String(contentsOf: root.appendingPathComponent("PrivateInteractionRouter.swift"), encoding: .utf8)
        let part = router[try #require(router.range(of: "func handlePrivateReply(")).lowerBound...]
        let mark = try #require(part.range(of: "PrivateInteractionStore.shared.markPrivate("))
        let save = try #require(part.range(of: "EventPersistQueue.shared.enqueue("))
        #expect(mark.lowerBound < save.lowerBound)
    }

    @Test func aQuotedPrivateReply_leavesWithItsAccount() async throws {
        try await withPhone { phone in
            let reply = phone.rumor(by: phone.other, answering: try phone.note(by: phone.me))
            await arrive(reply, for: phone.me)
            #expect(await QuotedNoteCache.shared.fetch(eventId: reply.id, relayHints: [])?.id == reply.id)
            PrivateInteractionStore.shared.bind(activePubkey: phone.second.pubkey)
            #expect(QuotedNoteCache.shared.cached(eventId: reply.id) == nil)
        }
    }

    /// Anything read from the saved posts goes through the check, also in code added later.
    @Test func everyReadOfSavedPosts_asksWhoseItIs() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let store = try String(contentsOf: root.appendingPathComponent("EventStore.swift"), encoding: .utf8)
        // In `shown`, and in `removeByAuthor`, which shows nothing.
        #expect(store.components(separatedBy: "toNostrEvent()").count - 1 == 2)
        let app = try String(contentsOf: root.appendingPathComponent("wisp/ContentView.swift"), encoding: .utf8)
        let bind = try #require(app.range(of: "PrivateInteractionStore.shared.bind(activePubkey: newPubkey)"))
        #expect(app[bind.upperBound...].prefix(200).contains("EngagementRepository.shared.clear()"))
    }

    // MARK: Sending

    @Test func repost_andPin_refuse() async throws {
        try await withPhone { phone in
            let reply = try await phone.savedPrivateReply(by: phone.me)
            await #expect(throws: RepostSender.SendError.privatePost) {
                try await RepostSender.shared.repost(reply, keypair: phone.second)
            }
            await #expect(throws: PinNoteSender.SendError.privatePost) {
                try await PinNoteSender.shared.setPinned(noteId: reply.id, pinned: true, keypair: phone.me)
            }
            #expect(phone.sent.isEmpty)

            // The same call on a public post does send.
            try await RepostSender.shared.repost(try phone.note(by: phone.other), keypair: phone.second)
            #expect(phone.sent.map(\.kind) == [6])
        }
    }

    @Test func aReaction_neverGoesOutPublicly() async throws {
        try await withPhone { phone in
            let reply = try await phone.savedPrivateReply(by: phone.other)
            // The second account has no inbox in memory here, so it can't react privately.
            try? await ReactionSender.shared.react(to: reply, keypair: phone.second, picked: .unicode("🍲"))
            #expect(!phone.sent.contains { $0.kind == Nip25.kindReaction })

            try await ReactionSender.shared.react(to: try phone.note(by: phone.other), keypair: phone.second, picked: .unicode("🍲"))
            #expect(phone.sent.contains { $0.kind == Nip25.kindReaction })
        }
    }

    @Test func aReport_namesThePersonOnly() async throws {
        try await withPhone { phone in
            for (post, isNamed) in [
                (try await phone.savedPrivateReply(by: phone.other), false), (try phone.note(by: phone.other), true),
            ] {
                var report: NostrEvent?
                _ = await ReportSender.submit(
                    target: .event(post), category: .spam, reason: "", keypair: phone.me, relays: ["wss://relay.test"],
                    publish: { event, _ in report = event; return [] }
                )
                let json = try #require(report).toJSON()
                #expect(json.contains(phone.other.pubkey))
                #expect(json.contains(post.id) == isNamed)
            }
        }
    }

    @Test func cheffysAnswer_isNotSent() async throws {
        try await withPhone { phone in
            let reply = try await phone.savedPrivateReply(by: phone.other)
            guard case .failed = await RelayNoteReviewReplyPublisher().publish(content: "Nice", parent: reply, keypair: phone.me) else {
                Issue.record("not refused"); return
            }
            #expect(phone.sent.isEmpty)
        }
    }

    @Test func aList_onlyHoldsItInTheEncryptedPart() async throws {
        try await withPhone { phone in
            let reply = try await phone.savedPrivateReply(by: phone.other)
            PrivateInteractionStore.shared.markPrivate(reply.id, for: phone.me.pubkey)
            var relays = ListRelays.live
            relays.isLoggedIn = { _ in true }
            // A changed list is read before it's sent again: they answer, and have no other version.
            relays.fetch = { _, _, _ in ([], true, true) }
            let repo = NoteListRepository(relays: relays)
            let list = try #require(await repo.createList(name: "Dinner \(UUID().uuidString)", keypair: phone.me).list)
            await repo.addNote(reply.id, to: list.dTag, isPrivate: false, keypair: phone.me)
            #expect(repo.list(dTag: list.dTag)?.publicNotes == [])
            #expect(repo.list(dTag: list.dTag)?.privateNotes == [reply.id])
            await repo.setNotePrivacy(reply.id, in: list.dTag, isPrivate: false, keypair: phone.me)
            #expect(repo.list(dTag: list.dTag)?.publicNotes == [])
            let started = try #require(await repo.createList(name: "Lunch \(UUID().uuidString)", with: reply.id, keypair: phone.me).list)
            #expect(repo.list(dTag: started.dTag)?.publicNotes == [])
            #expect(repo.list(dTag: started.dTag)?.privateNotes == [reply.id])
            // Only the newest version of a list goes out, so their number isn't fixed.
            let tags = [list.dTag, started.dTag]
            #expect(await eventually {
                tags.allSatisfy { tag in !repo.changes.hasWaiting(tag) && phone.sent.contains { ListChanges.dTag(of: $0) == tag && !$0.content.isEmpty } }
            })
            #expect(!phone.sent.contains { $0.toJSON().contains(reply.id) })
            await repo.deleteList(dTag: list.dTag, keypair: phone.me)
            await repo.deleteList(dTag: started.dTag, keypair: phone.me)
            #expect(await eventually {
                tags.allSatisfy { tag in !repo.changes.hasWaiting(tag) && phone.sent.contains { ListChanges.dTag(of: $0) == tag && ListChanges.isRemoval($0) } }
            })
            #expect(!phone.sent.contains { $0.toJSON().contains(reply.id) })
        }
    }

    /// Deleted on this phone, without a public request, and the gift wrap doesn't bring it back.
    @Test func deleting_staysOnThisPhone() async throws {
        try await withPhone { phone in
            let reply = try await phone.savedPrivateReply(by: phone.me)
            try await DeletionSender.shared.delete(reply, keypair: phone.me)
            #expect(phone.sent.isEmpty)
            #expect(await !EventStore.shared.isUnsignedPost(reply.id))
            #expect(PrivateInteractionStore.shared.contains(reply.id))

            await PrivateInteractionRouter.handleRumor(
                rumor: Rumor(pubkey: reply.pubkey, createdAt: reply.createdAt, kind: 1, content: reply.content, tags: reply.tags, id: reply.id),
                giftWrap: reply, relayUrl: "", keypair: phone.me
            )
            await EventPersistQueue.shared.flush()
            #expect(await !EventStore.shared.isUnsignedPost(reply.id))
        }
    }

    /// It has no signature, so this comes before the check of one. A public post without a valid
    /// one is refused, and neither is asked about, signed for or sent.
    @Test func deleting_needsNoSignature_andAsksNobody() async throws {
        try await withPhone { phone in
            var used: [String] = []
            let sender = DeletionSender(
                writeRelays: { _ in used.append("relays"); return [] },
                ask: { _, _ in used.append("ask"); return [] },
                sign: { _, _, _, _ in used.append("sign"); throw DeletionSender.SendError.missingKey },
                send: { _, _ in used.append("send"); return true }
            )
            let reply = try await phone.savedPrivateReply(by: phone.me)
            var left: [String] = []
            let list = DeletedPosts { isDeleted in if isDeleted(reply) { left.append("told") } }
            defer { withExtendedLifetime(list) {} }
            #expect(try await sender.delete(reply, keypair: phone.me))
            #expect(used.isEmpty && phone.sent.isEmpty)
            #expect(await !EventStore.shared.isUnsignedPost(reply.id))
            #expect(DeletionTracker.shared.isDeleted(reply) && !sender.isDeleting(reply))
            #expect(await eventually { left == ["told"] }, "open lists drop it")

            let open = try phone.note(by: phone.me)
            let changed = NostrEvent(id: open.id, pubkey: open.pubkey, kind: 1, createdAt: open.createdAt, tags: [], content: "other", sig: open.sig)
            await #expect(throws: DeletionSender.SendError.unchecked) { try await sender.delete(changed, keypair: phone.me) }
            #expect(used.isEmpty && !DeletionTracker.shared.isDeleted(open))
        }
    }

    /// Taking a private reaction back needs its id: from the phone it was sent on, and from the
    /// copy that comes back from the inbox.
    @Test func aPrivateReaction_canBeTakenBack() async throws {
        try await withPhone { phone in
            let settings = RelaySettingsRepository.shared
            settings.ensureLoaded(pubkey: phone.me.pubkey)
            settings.useDmRelayHere("wss://\(phone.host)", pubkey: phone.me.pubkey)
            @MainActor func myReaction(on id: String) -> String? {
                EngagementRepository.shared.box(for: id).counts.reactors.first { $0.pubkey == phone.me.pubkey }?.reactionEventId
            }
            let first = try await phone.savedPrivateReply(by: phone.other)
            let sent = try await PrivateReactionPublisher.react(target: first, keypair: phone.me, picked: .unicode("🍲"))
            #expect(myReaction(on: first.id) == sent.id)

            let second = try await phone.savedPrivateReply(by: phone.other)
            let tags = [["e", second.id], ["p", phone.other.pubkey], ["k", "1"]], at = NostrClock.now()
            let copy = Rumor(
                pubkey: phone.me.pubkey, createdAt: at, kind: Nip25.kindReaction, content: "🍲", tags: tags,
                id: NostrEvent.computeId(pubkey: phone.me.pubkey, createdAt: at, kind: Nip25.kindReaction, tags: tags, content: "🍲")
            )
            @MainActor func arrive() async { await PrivateInteractionRouter.handleRumor(rumor: copy, giftWrap: second, relayUrl: "", keypair: phone.me) }
            await arrive()
            #expect(myReaction(on: second.id) == copy.id)

            phone.sent = []
            EngagementRepository.shared.undoReaction(eventId: second.id, pubkey: phone.me.pubkey, emoji: "🍲")
            try await DeletionSender.shared.deleteById(copy.id, kind: Nip25.kindReaction, keypair: phone.me)
            await arrive()
            #expect(myReaction(on: second.id) == nil, "the gift wrap doesn't bring it back")
            #expect(phone.sent.isEmpty)
        }
    }

    // MARK: The composer

    private func composer(_ phone: Phone, answering parent: NostrEvent, text: String = "me too") -> ComposeViewModel {
        let vm = ComposeViewModel(keypair: phone.me, mode: .reply(parent: parent, root: nil))
        vm.content = text
        return vm
    }

    private func autosave(_ phone: Phone, _ parent: NostrEvent) -> String {
        "compose_autosave_reply_\(phone.me.pubkey)_\(parent.id)"
    }

    /// Opened before anything was known about the post it answers.
    @Test func anAnswer_isDecidedAgainWhenItsSent_andComesFromTheChosenAccount() async throws {
        try await withPhone { phone in
            let parent = try await phone.savedPrivateReply(by: phone.other)
            let vm = composer(phone, answering: parent)
            #expect(!vm.isPrivate)
            vm.signingKeypair = phone.second
            vm.publishNow()
            #expect(await eventually { vm.publishedEventId != nil })
            #expect(phone.sent.map(\.kind) == [Nip17.Kind.giftWrap, Nip17.Kind.giftWrap])
            let wrap = try #require(phone.sent.first)
            let rumor = try Nip17.unwrapGiftWrap(recipientPrivkey32: try #require(Hex.decode(phone.other.privkey)), giftWrap: wrap)
            #expect(rumor.pubkey == phone.second.pubkey)
            #expect(rumor.content == "me too")
            #expect(!phone.sent.contains { $0.toJSON().contains(phone.me.pubkey) || $0.toJSON().contains(parent.id) })
        }
    }

    @Test func anAnswerThatCantBeSentPrivately_keepsItsText() async throws {
        try await withPhone { phone in
            phone.accepts = false
            let vm = composer(phone, answering: try phone.note(by: phone.other))
            vm.signingKeypair = phone.second
            vm.togglePrivate()
            vm.publishNow()
            #expect(await eventually { vm.lastError != nil && !vm.isPublishing })
            #expect(vm.publishedEventId == nil)
            #expect(vm.content == "me too")
            #expect(phone.sent.map(\.kind) == [Nip17.Kind.giftWrap], "no copy to itself when the other person can't get it")
        }
    }

    /// Whom each gift wrap is addressed to, in the order they went out.
    func recipients(_ phone: Phone) -> [String] {
        phone.sent.filter { $0.kind == Nip17.Kind.giftWrap }.compactMap { $0.tags.first { $0.first == "p" }?[1] }
    }

    /// Only `me` can read the own copy, so it can't stand in for the other person's.
    @Test(arguments: [true, false])
    func aReplyTheOtherPersonCantGet_isNotSent_andLeavesNoCopy(isActive: Bool) async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.other.pubkey]
            let parent = try phone.note(by: phone.other)
            let logins = RelayLogins(activeAccount: { isActive ? phone.me.pubkey : nil })
            func send() async throws -> NostrEvent {
                try await PrivateReplyPublisher.send(keypair: phone.me, parent: parent, content: "me too", logins: logins)
            }
            do {
                let reply = try await send()
                Issue.record("Reported as sent: \(reply.id)")
            } catch PrivateReplyPublisher.SendError.publishFailed {}
            #expect(recipients(phone) == [phone.other.pubkey])

            // Trying again leaves one copy, not two.
            phone.refusedFor = []
            phone.sent = []
            let reply = try await send()
            #expect(recipients(phone) == [phone.other.pubkey, phone.me.pubkey])
            #expect(PrivateInteractionStore.shared.contains(reply.id))
        }
    }

    @Test(arguments: [true, false])
    func aReplyWithoutItsOwnCopy_isStillSent(isActive: Bool) async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.me.pubkey]
            let logins = RelayLogins(activeAccount: { isActive ? phone.me.pubkey : nil })
            let reply = try await PrivateReplyPublisher.send(
                keypair: phone.me, parent: try phone.note(by: phone.other), content: "me too", logins: logins
            )
            #expect(recipients(phone) == [phone.other.pubkey, phone.me.pubkey])
            #expect(PrivateInteractionStore.shared.contains(reply.id))
        }
    }

    /// The picker doesn't offer such an account, but its key can be gone by the time it's sent.
    @Test func anAccountThatCantSign_sendsNothing_andKeepsTheText() async throws {
        try await withPhone { phone in
            let vm = composer(phone, answering: try phone.note(by: phone.other))
            vm.signingKeypair = Keypair(privkey: "", pubkey: phone.second.pubkey)
            vm.togglePrivate()
            vm.publishNow()
            #expect(await eventually { vm.lastError != nil && !vm.isPublishing })
            #expect(vm.publishedEventId == nil && vm.content == "me too")
            #expect(phone.sent.isEmpty)
        }
    }

    @Test func aQuote_isRefused() async throws {
        try await withPhone { phone in
            let reply = try await phone.savedPrivateReply(by: phone.other)
            let vm = ComposeViewModel(keypair: phone.me, mode: .quote(reply))
            vm.content = "look"
            vm.publishNow()
            #expect(await eventually { vm.lastError == ComposeViewModel.privateQuoteMessage })
            #expect(phone.sent.isEmpty)
        }
    }

    @Test func turningTheSwitchOn_removesTheSavedText() async throws {
        try await withPhone { phone in
            let parent = try phone.note(by: phone.other), key = autosave(phone, parent)
            let vm = composer(phone, answering: parent)
            vm.writeLocalAutosave()
            #expect(UserDefaults.standard.dictionary(forKey: key) != nil)
            #expect(!composer(phone, answering: parent).isPrivate, "it was written with the switch off")

            vm.scheduleLocalAutosave()
            vm.togglePrivate()
            vm.flushLocalAutosave()
            try await Task.sleep(for: .milliseconds(600))
            #expect(UserDefaults.standard.dictionary(forKey: key) == nil)
        }
    }

    @Test func anOlderSavedAnswer_opensAsPrivate_andLeavesThePhone() async throws {
        try await withPhone { phone in
            let parent = try phone.note(by: phone.other), key = autosave(phone, parent)
            UserDefaults.standard.set(["content": "older"], forKey: key)
            let vm = ComposeViewModel(keypair: phone.me, mode: .reply(parent: parent, root: nil))
            #expect(vm.content == "older")
            #expect(vm.isPrivate && !vm.isPrivateLocked)
            #expect(UserDefaults.standard.dictionary(forKey: key) == nil)
        }
    }

    // MARK: Drafts

    @Test func aPrivateDraft_keepsItsMark_inTheEncryptedPartOnly() async throws {
        try await withPhone { phone in
            let vm = composer(phone, answering: try phone.note(by: phone.other))
            vm.savesPrivateDrafts = true
            vm.togglePrivate()
            let saved = try #require(await vm.saveDraft())
            #expect(saved.privateReply == true)
            #expect(vm.draftSaved)
            let wrapper = try #require(phone.sent.first)
            #expect(phone.sent.count == 1 && wrapper.kind == Nip37.kindDraft)
            #expect(!wrapper.toJSON().contains("private_reply") && !wrapper.toJSON().contains("me too"))
            let inner = try await Signer.nip44Decrypt(keypair: phone.me, peerPubkey: phone.me.pubkey, payload: wrapper.content)
            #expect(inner.contains(#""private_reply":true"#))
            #expect(Nip37.parseDraft(wrapper: wrapper, decryptedJSON: inner)?.privateReply == true)
        }
    }

    @Test func aFailedSave_keepsTheComposerAndTheText() async throws {
        try await withPhone { phone in
            phone.accepts = false
            let vm = composer(phone, answering: try phone.note(by: phone.other))
            vm.savesPrivateDrafts = true
            vm.togglePrivate()
            #expect(await vm.saveDraft() == nil)
            #expect(!vm.draftSaved && vm.lastError != nil && vm.content == "me too")
            #expect(vm.currentDraftId == nil, "or the local autosave would stop")
            phone.accepts = true
            #expect(await vm.saveDraft() != nil)
            let ids = phone.sent.compactMap { $0.tags.first { $0.first == "d" }?.last }
            #expect(ids.count == 2 && Set(ids).count == 1)
        }
    }

    /// Not in this version. Turn this around together with the flag.
    @Test func privateRepliesAreNotSavedAsDrafts() {
        #expect(!FeatureFlags.privateReplyDraftsEnabled)
        #expect(!ComposeViewModel(keypair: Phone.account()).savesPrivateDrafts)
    }

    /// What Save Draft and closing the composer both do.
    @Test func savingAPrivateReply_saysWhyNot_andKeepsTheText() async throws {
        try await withPhone { phone in
            let parent = try phone.note(by: phone.other)
            let vm = composer(phone, answering: parent)
            vm.togglePrivate()
            #expect(await vm.saveDraft() == nil)
            #expect(vm.lastError == ComposeViewModel.privateDraftMessage)
            #expect(!vm.draftSaved && !vm.isSavingDraft && vm.currentDraftId == nil && vm.content == "me too" && vm.isPrivate)
            #expect(phone.sent.isEmpty)
            vm.flushLocalAutosave()
            #expect(UserDefaults.standard.dictionary(forKey: autosave(phone, parent)) == nil)

            // An answer to a private reply is private without the switch.
            let hidden = try await phone.savedPrivateReply(by: phone.other)
            let answer = composer(phone, answering: hidden)
            #expect(await answer.saveDraft() == nil)
            #expect(answer.lastError == ComposeViewModel.privateDraftMessage && phone.sent.isEmpty)

            // Turned off, it's a normal reply, and the message goes. Any other one stays.
            vm.togglePrivate()
            #expect(!vm.isPrivate && vm.lastError == nil)
            vm.lastError = "something else"
            vm.togglePrivate()
            vm.togglePrivate()
            #expect(!vm.isPrivate && vm.lastError == "something else")
            #expect(await vm.saveDraft()?.privateReply == false)
            #expect(vm.draftSaved && vm.lastError == nil && phone.sent.map(\.kind) == [Nip37.kindDraft])
        }
    }

    @Test func aPrivateReplyThatWasNotSent_isNotSavedAsADraft() async throws {
        try await withPhone { phone in
            phone.accepts = false
            let vm = composer(phone, answering: try phone.note(by: phone.other))
            vm.togglePrivate()
            vm.publishNow()
            #expect(await eventually { vm.lastError != nil && !vm.isPublishing })
            #expect(vm.lastError == ComposeViewModel.privateReplyNotConfirmedMessage && vm.content == "me too")
            phone.accepts = true
            #expect(await vm.saveDraft() == nil)
            #expect(vm.content == "me too" && vm.lastError == ComposeViewModel.privateDraftMessage)
            #expect(!phone.sent.contains { $0.kind == Nip37.kindDraft })
        }
    }

    /// One from an earlier version, or from the other app.
    @Test func aSavedPrivateDraft_opensAsPrivate_andStaysAsItWas() async throws {
        try await withPhone { phone in
            let parent = try phone.note(by: phone.other)
            await EventStore.shared.persist([parent])
            for mark in [true, nil] as [Bool?] {
                let vm = ComposeViewModel(keypair: phone.me)
                vm.loadDraft(Nip37.Draft(
                    dTag: "saved", innerKind: 1, content: "text", tags: [["e", parent.id, "", "reply"], ["p", parent.pubkey]],
                    createdAt: 1, wrapperEventId: "w", privateReply: mark
                ))
                #expect(vm.isPrivate)
                vm.content = "text, and more"
                #expect(await vm.saveDraft() == nil)
                #expect(vm.lastError == ComposeViewModel.privateDraftMessage && vm.content == "text, and more")
                #expect(vm.currentDraftId == "saved" && !vm.draftSaved)
                vm.flushLocalAutosave()
                #expect(UserDefaults.standard.dictionary(forKey: autosave(phone, parent)) == nil)
            }
            #expect(phone.sent.isEmpty)
        }
    }

    @Test func aDraftsSwitch_isRestored() async throws {
        try await withPhone { phone in
            let open = try phone.note(by: phone.other)
            let hidden = try await phone.savedPrivateReply(by: phone.other)
            PrivateInteractionStore.shared.markPrivate(hidden.id, for: phone.me.pubkey)
            @MainActor func opened(_ parent: NostrEvent, _ mark: Bool?) -> ComposeViewModel {
                let vm = ComposeViewModel(keypair: phone.me)
                vm.loadDraft(Nip37.Draft(
                    dTag: "d", innerKind: 1, content: "text", tags: [["e", parent.id, "", "reply"], ["p", parent.pubkey]],
                    createdAt: 1, wrapperEventId: "w", privateReply: mark
                ))
                return vm
            }
            for (mark, isOn) in [(nil, true), (true, true), (false, false)] as [(Bool?, Bool)] {
                let vm = opened(open, mark)
                #expect(vm.isPrivate == isOn && !vm.isPrivateLocked)
                let answer = opened(hidden, mark)
                #expect(answer.isPrivate && answer.isPrivateLocked)
                #expect(answer.publishRoute == .privateReply)
            }
            let post = ComposeViewModel(keypair: phone.me)
            post.loadDraft(Nip37.Draft(dTag: "d", innerKind: 1, content: "text", tags: [], createdAt: 1, wrapperEventId: "w"))
            #expect(!post.isPrivate)
        }
    }

    /// Saved before drafts named the author. The last `p` is someone mentioned in the text.
    private func oldDraft(_ phone: Phone, answering id: String, marker: String = "reply", people: [String]) -> ComposeViewModel {
        let vm = ComposeViewModel(keypair: phone.me)
        vm.loadDraft(Nip37.Draft(
            dTag: "old", innerKind: 1, content: "about you",
            tags: [["e", id, "", marker]] + people.map { ["p", $0] }, createdAt: 1, wrapperEventId: "w"
        ))
        return vm
    }

    private func author(_ vm: ComposeViewModel) -> String? {
        if case .reply(let parent, _) = vm.mode { parent.pubkey } else { nil }
    }

    @Test func anOldDraft_goesToTheAuthorOfThePost_notToSomeoneMentioned() async throws {
        try await withPhone { phone in
            let post = try phone.note(by: phone.other)
            await EventStore.shared.persist([post])
            for (marker, people) in [("reply", [phone.other.pubkey, phone.second.pubkey]),
                                     ("root", [phone.second.pubkey, phone.other.pubkey])] {
                phone.sent = []
                let vm = oldDraft(phone, answering: post.id, marker: marker, people: people)
                #expect(vm.isPrivate && author(vm) == phone.second.pubkey, "the guess is wrong here")
                vm.publishNow()
                #expect(await eventually { vm.lastError == ComposeViewModel.answeredAuthorChangedMessage && !vm.isPublishing })
                #expect(phone.sent.isEmpty, "the name shown was wrong, so nothing goes out yet")
                #expect(author(vm) == phone.other.pubkey)

                vm.publishNow()
                #expect(await eventually { vm.publishedEventId != nil })
                let wraps = phone.sent.filter { $0.kind == Nip17.Kind.giftWrap }
                #expect(wraps.count == 2)
                #expect(!wraps.contains { $0.tags.contains(["p", phone.second.pubkey]) })
                let key = try #require(Hex.decode(phone.other.privkey))
                #expect(wraps.contains { (try? Nip17.unwrapGiftWrap(recipientPrivkey32: key, giftWrap: $0))?.content == "about you" })
            }
        }
    }

    /// The post isn't on this phone, and none of the made-up relays answers.
    @Test func anOldDraft_whosePostCantBeFound_isNotSent_andNeverNamesTheGuess() async throws {
        try await withPhone { phone in
            let post = try phone.note(by: phone.other)
            let vm = oldDraft(phone, answering: post.id, people: [phone.other.pubkey, phone.second.pubkey])
            vm.publishNow()
            var waited = 0
            while vm.lastError == nil, waited < 100 { waited += 1; try await Task.sleep(for: .milliseconds(200)) }
            #expect(vm.lastError == ComposeViewModel.answeredPostMissingMessage)
            #expect(phone.sent.isEmpty && vm.publishedEventId == nil && vm.content == "about you")

            vm.savesPrivateDrafts = true
            let saved = try #require(await vm.saveDraft())
            let answered = try #require(saved.tags.first { $0.first == "e" && $0[1] == post.id })
            #expect(answered.count == 4, "saving again must not turn the guess into a known author")
        }
    }

    /// The id only fits the real author.
    @Test func aSavedPostWithTheWrongAuthor_provesNothing() async throws {
        try await withPhone { phone in
            let post = try phone.note(by: phone.other)
            await EventStore.shared.persist([NostrEvent(
                id: post.id, pubkey: phone.second.pubkey, kind: post.kind, createdAt: post.createdAt,
                tags: post.tags, content: post.content, sig: post.sig
            )])
            let vm = oldDraft(phone, answering: post.id, people: [phone.other.pubkey])
            await vm.findAnsweredAuthor()
            #expect(author(vm) == phone.other.pubkey)
            vm.publishNow()
            var waited = 0
            while vm.lastError == nil, waited < 100 { waited += 1; try await Task.sleep(for: .milliseconds(200)) }
            #expect(vm.lastError == ComposeViewModel.answeredPostMissingMessage)
            #expect(phone.sent.isEmpty)
        }
    }

    /// Logging out removes an account's marks and leaves the saved posts.
    @Test func aMissingMark_isBackAfterReadingTheSavedPosts() async throws {
        try await withPhone { phone in
            let reply = try await phone.savedPrivateReply(by: phone.other)
            let name = "private-reply-tests-\(UUID().uuidString)"
            let defaults = try #require(UserDefaults(suiteName: name))
            defer { defaults.removePersistentDomain(forName: name) }
            let store = PrivateInteractionStore(defaults: defaults)
            store.bind(activePubkey: phone.second.pubkey)
            await store.readSavedPosts()
            #expect(store.contains(reply.id))
            #expect(NostrFilter(ids: [reply.id]).withoutPrivatePosts(store) == nil)
        }
    }

    // MARK: What a relay gets to see

    /// Keeps every frame it's sent.
    private nonisolated final class ListeningRelay: @unchecked Sendable {
        private let listener: NWListener
        private let queue = DispatchQueue(label: "listening-relay")
        private let lock = NSLock()
        private var connections: [NWConnection] = []
        private var received: [String] = []

        init() throws {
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

        var frames: [String] { lock.withLock { received } }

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
                lock.withLock { received.append(String(decoding: data, as: UTF8.self)) }
                receive(on: connection)
            }
        }
    }

    @Test func relays_areNeverAskedAboutIt_orSentIt() async throws {
        try await withPhone { phone in
            let relay = try ListeningRelay()
            let url = await relay.start()
            defer { relay.stop() }
            let reply = try await phone.savedPrivateReply(by: phone.other)
            PrivateInteractionStore.shared.markPrivate(reply.id, for: phone.me.pubkey)
            let open = try phone.note(by: phone.other)
            let both = [reply.id, open.id]

            _ = await RelayPool.query(relays: [url], filter: NostrFilter(ids: [reply.id]), timeout: 1)
            _ = await RelayPool.publish(event: reply, to: [url], timeout: 1)
            #expect(relay.frames.isEmpty)

            _ = await RelayPool.query(relays: [url], filter: NostrFilter(ids: both), timeout: 1)
            let live = RelayPool.subscribe(relays: [url], filters: [
                NostrFilter(kinds: [1], eTags: both), NostrFilter(kinds: [1111], capitalETags: [reply.id]),
            ], id: "live-\(UUID().uuidString.prefix(6))")
            let quotes = RelayPool.subscribe(
                queries: [RelayQuery(relayUrl: url, filter: NostrFilter(kinds: [1], qTags: both))], id: "q-\(UUID().uuidString.prefix(6))"
            )
            for await _ in RelayPool.stream(queries: [RelayQuery(relayUrl: url, filter: NostrFilter(kinds: [7], eTags: both))], timeout: 1) {}
            #expect(await eventually { relay.frames.filter { $0.contains(open.id) }.count == 4 })
            live.cancel()
            quotes.cancel()
            #expect(!relay.frames.contains { $0.contains(reply.id) })
            #expect(!relay.frames.contains { $0.contains("1111") }, "a request with nothing left to ask for is dropped")
        }
    }
}
