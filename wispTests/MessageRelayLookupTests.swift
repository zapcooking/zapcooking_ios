import Foundation
import Testing
@testable import wisp

/// Where a private message goes: the person's message relays, looked up again when that was a while
/// ago or when nothing got through. In the suite of the private replies, so the tests run one at a time.
extension PrivateReplySafetyTests {

    enum Private: CaseIterable { case message, reaction, replyReaction, reply }

    /// Whether it counts as sent.
    private func send(_ what: Private, _ phone: Phone) async throws -> Bool {
        phone.knowOwnInbox()
        let people = [phone.other.pubkey]
        switch what {
        case .message:
            let repo = DmRepository()
            repo.bind(activePubkey: phone.me.pubkey)
            let chat = DmConversationViewModel(keypair: phone.me, participants: people, repo: repo)
            chat.draft = "dinner?"
            chat.send()
            // Until it's saved, too: every chat here starts empty, so the same words again in the
            // same second are the same message, and that one can't start before the last is over.
            func isOver() -> Bool {
                guard let last = chat.messages.last else { return true }
                return last.sendState != .sending && !PrivateDelivery.isSending(last.rumorId, from: last.senderPubkey)
            }
            // A lookup that fails may take a while.
            for _ in 0..<5 where !isOver() { _ = await eventually { isOver() } }
            return chat.messages.last?.sendState == .sent
        case .reaction:
            let id = Hex.encode(Schnorr.randomPrivkey())
            let message = DmMessage(id: id, senderPubkey: phone.other.pubkey, content: "dinner?", createdAt: 1,
                                    giftWrapId: id, rumorId: id, replyToId: nil, participants: people)
            return await (try? DmReactionPublisher.react(
                message: message, participants: people, conversationKey: DmRepository.conversationKey(participants: people + [phone.me.pubkey]),
                keypair: phone.me, picked: .unicode("🍲")
            )) != nil
        case .replyReaction:
            let reply = phone.rumor(by: phone.other, answering: try phone.note(by: phone.me))
            return await (try? PrivateReactionPublisher.react(target: reply, keypair: phone.me, picked: .unicode("🍲"))) != nil
        case .reply:
            let post = try phone.note(by: phone.other)
            return await (try? PrivateReplyPublisher.send(keypair: phone.me, parent: post, content: "me too")) != nil
        }
    }

    /// Where the gift wraps for `other` went, and which they were.
    private func places(_ phone: Phone) -> [[String]] { theirs(phone).map(\.1) }
    private func wraps(_ phone: Phone) -> [String] { theirs(phone).map(\.0) }
    private func theirs(_ phone: Phone) -> [(String, [String])] {
        zip(phone.sent, phone.sentTo).filter { $0.0.tags.first { $0.first == "p" }?[1] == phone.other.pubkey }.map { ($0.0.id, $0.1) }
    }

    private func isLookedUp(_ phone: Phone) -> Bool {
        phone.lookups.contains("\(Nip51Lists.kindDmRelays) \(phone.other.pubkey)")
    }

    // MARK: Moved to another relay

    /// The saved list names a relay that has closed, and there is a newer one. Nil: saved by an
    /// older version of the app.
    @Test(arguments: [nil, 7 * 3600, -3600])
    func aListFromAWhileAgo_isLookedUpBeforeSending(ago: Int?) async throws {
        try await withPhone { phone in
            let old = "wss://closed.\(phone.host)"
            phone.closed = [old]
            phone.saveList(of: phone.other, [old], at: 1000, ago: ago)
            phone.published = [try Phone.list(of: phone.other, [phone.relay], at: 2000)]
            #expect(try await send(.message, phone))
            #expect(places(phone) == [[phone.relay]])
            #expect(RelayListRepository.shared.cachedDmRelays(phone.other.pubkey) == [phone.relay])
        }
    }

    /// Looked up an hour ago, and moved since.
    @Test(arguments: Private.allCases)
    func whoeverWasMissed_getsTheSameGiftWrapAtTheirNewRelay(what: Private) async throws {
        try await withPhone { phone in
            let old = "wss://closed.\(phone.host)"
            phone.closed = [old]
            phone.saveList(of: phone.other, [old], at: 1000, ago: 3600)
            phone.published = [try Phone.list(of: phone.other, [old, phone.relay], at: 2000)]
            #expect(try await send(what, phone))
            #expect(places(phone) == [[old], [phone.relay]], "not a second time to the one that refused")
            #expect(Set(wraps(phone)).count == 1)
        }
    }

    @Test func aRecentList_isUsedWithoutAsking_andNothingIsSentTwiceWhenNothingChanged() async throws {
        try await withPhone { phone in
            phone.saveList(of: phone.other, [phone.relay], at: 1000, ago: 3600)
            let isSent = try await send(.message, phone)
            #expect(isSent && !isLookedUp(phone))

            phone.closed = [phone.relay]
            phone.sent = []
            phone.sentTo = []
            #expect(try await !send(.message, phone))
            #expect(isLookedUp(phone) && wraps(phone).count == 1)

            // Looked up at the start of this one, so not again at its end.
            phone.saveList(of: phone.other, [phone.relay], at: 1000, ago: 7 * 3600)
            phone.lookups = []
            #expect(try await !send(.message, phone))
            #expect(phone.lookups.filter { $0 == "\(Nip51Lists.kindDmRelays) \(phone.other.pubkey)" }.count == 1)
        }
    }

    // MARK: Couldn't look

    @Test(arguments: Private.allCases)
    func withoutAnAnswer_aPersonIsMissed_andNothingIsSaved(what: Private) async throws {
        try await withPhone { phone in
            phone.forgetList(of: phone.other)
            phone.answering = 0
            #expect(try await !send(what, phone))
            #expect(phone.sent.isEmpty, "not to the ordinary relays either: they may have a list")
            #expect(RelayListRepository.shared.cachedDmRelays(phone.other.pubkey) == nil)

            phone.answering = .max
            phone.published = [try Phone.list(of: phone.other, [phone.relay], at: 2000)]
            #expect(try await send(what, phone))
        }
    }

    /// The composer keeps the text, and doesn't say that the person has no relays.
    @Test func aPrivateReply_saysWhetherTheyHaveNoRelays_orItCouldntLook() async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            for hasNone in [false, true] {
                phone.forgetList(of: phone.other)
                phone.answering = hasNone ? .max : 0
                if hasNone { phone.forgetRelays(of: phone.other) }
                let vm = ComposeViewModel(keypair: phone.me, mode: .reply(parent: try phone.note(by: phone.other), root: nil))
                vm.content = "me too"
                vm.isPrivate = true
                vm.publishNow()
                for _ in 0..<5 where vm.lastError == nil { _ = await eventually { vm.lastError != nil && !vm.isPublishing } }
                #expect(vm.lastError == (hasNone ? "Recipient has no DM relays." : ComposeViewModel.privateReplyNotConfirmedMessage))
                #expect(vm.content == "me too" && phone.sent.isEmpty)
            }
        }
    }

    @Test(arguments: [nil, 7 * 3600])
    func withoutAnAnswer_theSavedListIsUsed_andStaysAsItWas(ago: Int?) async throws {
        try await withPhone { phone in
            phone.saveList(of: phone.other, [phone.relay], at: 1000, ago: ago)
            phone.answering = 0
            #expect(try await send(.message, phone))
            #expect(places(phone) == [[phone.relay]])
            let saved = try #require(UserDefaults.standard.dictionary(forKey: "peer_dm_relays_\(phone.other.pubkey)"))
            let at = saved["c"] as? Int
            #expect(ago == nil ? at == nil : at.map { NostrClock.now() - $0 >= 7 * 3600 } == true, "so it's looked up next time")
        }
    }

    // MARK: Which list

    @Test func aRealList_replacesASavedNoList_alsoWhenItIsOlder() async throws {
        try await withPhone { phone in
            let lists = RelayListRepository.shared, person = phone.other.pubkey
            let list = try Phone.list(of: phone.other, [phone.relay], at: 1000)
            for ago in [nil, 7 * 3600] as [Int?] {
                // Older versions dated "no list" when they looked.
                phone.saveList(of: phone.other, [], at: ago == nil ? NostrClock.now() : 0, ago: ago)
                phone.published = []
                phone.answering = 0
                #expect(await lists.lookUpDmRelays(person) == .failed)
                phone.answering = .max
                phone.published = [list]
                #expect(await lists.lookUpDmRelays(person) == .found([phone.relay]))
            }
            // What this version saves.
            phone.forgetList(of: phone.other)
            phone.published = []
            #expect(await lists.lookUpDmRelays(person) == .noList)
            phone.published = [list]
            #expect(await lists.lookUpDmRelays(person) == .noList, "known for some hours")
            #expect(await lists.lookUpDmRelays(person, checkedSince: NostrClock.now() + 1) == .found([phone.relay]))
        }
    }

    @Test func aSavedList_isOnlyReplacedByANewerGenuineOne() async throws {
        try await withPhone { phone in
            let lists = RelayListRepository.shared, person = phone.other.pubkey
            let saved = "wss://saved.example.com", other = "wss://other.example.com"
            let newer = try Phone.list(of: phone.other, [other], at: 3000)
            let forged = NostrEvent(id: newer.id, pubkey: newer.pubkey, kind: newer.kind, createdAt: 4000, tags: newer.tags, content: "", sig: newer.sig)
            for answer in [[], [try Phone.list(of: phone.other, [other], at: 1000)], [forged]] {
                phone.saveList(of: phone.other, [saved], at: 2000, ago: 7 * 3600)
                phone.published = answer
                #expect(await lists.lookUpDmRelays(person) == .found([saved]))
            }
            #expect(!lists.ingestDm(forged))
            #expect(lists.cachedDmRelays(person) == [saved])
            phone.published = [forged, newer]
            #expect(await lists.lookUpDmRelays(person) == .found([other]))
            // One without relays is an answer too.
            phone.saveList(of: phone.other, [saved], at: 2000, ago: 7 * 3600)
            phone.published = [try Phone.list(of: phone.other, [], at: 3000)]
            #expect(await lists.lookUpDmRelays(person) == .noList)
        }
    }

    /// "No list" needs one relay that answered in full, and none that sent something else.
    @Test func noList_needsAnAnswer() async throws {
        try await withPhone { phone in
            let lists = RelayListRepository.shared, person = phone.other.pubkey
            phone.forgetList(of: phone.other)
            phone.answering = 0
            #expect(await lists.lookUpDmRelays(person) == .failed)
            let real = try Phone.list(of: phone.other, [phone.relay], at: 3000)
            phone.answering = 1
            phone.published = [NostrEvent(id: real.id, pubkey: person, kind: real.kind, createdAt: 4000, tags: real.tags, content: "", sig: real.sig)]
            #expect(await lists.lookUpDmRelays(person) == .failed)
            #expect(lists.cachedDmRelays(person) == nil)
            phone.published = []
            #expect(await lists.lookUpDmRelays(person) == .noList)
            #expect(lists.cachedDmRelays(person) == [])
        }
    }

    // MARK: Only where the person reads

    /// Nobody reads their messages where they publish their posts.
    @Test(arguments: Private.allCases)
    func nothingGoesToTheRelaysSomeoneOnlyWritesTo(what: Private) async throws {
        try await withPhone { phone in
            phone.forgetList(of: phone.other)
            #expect(RelayListRepository.shared.ingest(try Phone.list(of: phone.other, [phone.relay], at: 3000, kind: 10002, tag: "r", marker: "write")))
            let isSent = try await send(what, phone)
            #expect(!isSent && phone.sent.isEmpty)
            #expect(RelayListRepository.shared.ingest(try Phone.list(of: phone.other, [phone.relay], at: 4000, kind: 10002, tag: "r", marker: "read")))
            #expect(try await send(what, phone))
            #expect(places(phone) == [[phone.relay]])
        }
    }

    // MARK: Ordinary relays, for someone without message relays

    private func isOrdinaryListLookedUp(_ phone: Phone) -> Bool { phone.lookups.contains("10002 \(phone.other.pubkey)") }

    @Test(arguments: [nil, 7 * 3600, -3600])
    func anOrdinaryListFromAWhileAgo_isLookedUpBeforeSending(ago: Int?) async throws {
        try await withPhone { phone in
            let old = "wss://closed.\(phone.host)"
            phone.closed = [old]
            try phone.saveOrdinaryList(of: phone.other, [old], at: 1000, ago: ago)
            phone.published = [try Phone.list(of: phone.other, [phone.relay], at: 2000, kind: 10002, tag: "r")]
            #expect(try await send(.message, phone))
            #expect(places(phone) == [[phone.relay]])
        }
    }

    @Test(arguments: Private.allCases)
    func whoeverWasMissed_getsItAtTheirNewOrdinaryRelay(what: Private) async throws {
        try await withPhone { phone in
            let old = "wss://closed.\(phone.host)"
            phone.closed = [old]
            try phone.saveOrdinaryList(of: phone.other, [old], at: 1000, ago: 3600)
            phone.published = [try Phone.list(of: phone.other, [old, phone.relay], at: 2000, kind: 10002, tag: "r")]
            #expect(try await send(what, phone))
            #expect(places(phone) == [[old], [phone.relay]])
            #expect(Set(wraps(phone)).count == 1)
        }
    }

    @Test func aRecentOrdinaryList_isUsedWithoutAsking() async throws {
        try await withPhone { phone in
            try phone.saveOrdinaryList(of: phone.other, [phone.relay], at: 1000, ago: 3600)
            let isSent = try await send(.message, phone)
            #expect(isSent && !isOrdinaryListLookedUp(phone))
            // One that comes in by itself may be old. So it's no reason not to look.
            try phone.saveOrdinaryList(of: phone.other, [phone.relay], at: 2000, ago: nil)
            #expect(RelayListRepository.shared.ingest(try Phone.list(of: phone.other, [phone.relay], at: 3000, kind: 10002, tag: "r")))
            #expect(try await send(.message, phone))
            #expect(isOrdinaryListLookedUp(phone))
        }
    }

    @Test func withoutAnAnswer_theSavedOrdinaryListIsUsed_butNotASavedNoList() async throws {
        try await withPhone { phone in
            let lists = RelayListRepository.shared, person = phone.other.pubkey
            try phone.saveOrdinaryList(of: phone.other, [phone.relay], at: 1000, ago: 7 * 3600)
            phone.answering = 0
            #expect(await lists.lookUpReadRelays(person) == [phone.relay])
            phone.lookups = []
            #expect(await lists.lookUpReadRelays(person) == [phone.relay])
            #expect(isOrdinaryListLookedUp(phone), "so it's looked up next time")

            // Another phone, without a list.
            UserDefaults.standard.removeObject(forKey: "relaylist_\(person)")
            let fresh = RelayListRepository(lookup: lists.lookup)
            #expect(await fresh.lookUpReadRelays(person) == nil)
            phone.answering = .max
            #expect(await fresh.lookUpReadRelays(person) == [])
            phone.answering = 0
            #expect(await fresh.lookUpReadRelays(person) == [], "known for some hours")
            #expect(await fresh.lookUpReadRelays(person, checkedSince: NostrClock.now() + 1) == nil)
            #expect(await fresh.getReadRelays(person).isEmpty)
            phone.answering = .max
            phone.published = [try Phone.list(of: phone.other, [phone.relay], at: 1000, kind: 10002, tag: "r")]
            #expect(await fresh.lookUpReadRelays(person, checkedSince: NostrClock.now() + 1) == [phone.relay])
        }
    }

    @Test func aSavedOrdinaryList_isOnlyReplacedByANewerGenuineOne() async throws {
        try await withPhone { phone in
            let lists = RelayListRepository.shared, person = phone.other.pubkey, other = "wss://other.example.com"
            let newer = try Phone.list(of: phone.other, [other], at: 3000, kind: 10002, tag: "r")
            let forged = NostrEvent(id: newer.id, pubkey: newer.pubkey, kind: 10002, createdAt: 4000, tags: newer.tags, content: "", sig: newer.sig)
            try phone.saveOrdinaryList(of: phone.other, [phone.relay], at: 2000, ago: nil)
            for (step, answer) in [[], [try Phone.list(of: phone.other, [other], at: 1000, kind: 10002, tag: "r")], [forged]].enumerated() {
                phone.published = answer
                #expect(await lists.lookUpReadRelays(person, checkedSince: NostrClock.now() + 1 + step) == [phone.relay])
            }
            phone.published = [forged, newer]
            #expect(await lists.lookUpReadRelays(person, checkedSince: NostrClock.now() + 9) == [other])
        }
    }

    @Test func ordinaryRelays_countAsUnknownWithoutAnAnswer() async throws {
        try await withPhone { phone in
            let lists = RelayListRepository(lookup: RelayListRepository.shared.lookup), person = phone.other.pubkey
            UserDefaults.standard.removeObject(forKey: "relaylist_\(person)")
            phone.answering = 0
            #expect(await lists.lookUpReadRelays(person) == nil)
            phone.answering = .max
            phone.published = [try Phone.list(of: phone.other, ["wss://writes.example.com"], at: 3000, kind: 10002, tag: "r", marker: "write")]
            #expect(await lists.lookUpReadRelays(person) == [])
        }
    }
}
