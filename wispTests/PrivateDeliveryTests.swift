import Foundation
import ObjectBox
import Testing
@testable import wisp

/// Messages and private reactions count as sent only when a relay of the other person has them.
/// In the suite of the private replies, so the tests run one at a time.
extension PrivateReplySafetyTests {

    // MARK: Messages

    private func chat(_ phone: Phone, with people: [Keypair]) -> (chat: DmConversationViewModel, repo: DmRepository) {
        phone.knowOwnInbox()
        // Its own store: Notifications lists what's in the shared one.
        let repo = DmRepository()
        repo.bind(activePubkey: phone.me.pubkey)
        return (DmConversationViewModel(keypair: phone.me, participants: people.map(\.pubkey).sorted(), repo: repo), repo)
    }

    private func send(_ text: String, in chat: DmConversationViewModel) async -> DmMessage? {
        chat.draft = text
        chat.send()
        return await finished(chat)
    }

    private func finished(_ chat: DmConversationViewModel) async -> DmMessage? {
        _ = await eventually {
            guard let last = chat.messages.last else { return true }
            return last.sendState != .sending && !PrivateDelivery.isSending(last.rumorId, from: last.senderPubkey)
        }
        return chat.messages.last
    }

    private func read(_ wrap: NostrEvent, as account: Keypair) throws -> Rumor {
        try Nip17.unwrapGiftWrap(recipientPrivkey32: Hex.decode(account.privkey) ?? Data(), giftWrap: wrap)
    }

    @Test func aMessageTheOtherPersonCantGet_isNotSent_andLeavesNoCopy() async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.other.pubkey]
            let (chat, _) = chat(phone, with: [phone.other])
            let failed = try #require(await send("dinner?", in: chat))
            #expect(failed.sendState == .failed)
            #expect(recipients(phone) == [phone.other.pubkey])
            let first = try read(try #require(phone.sent.first), as: phone.other)

            phone.refusedFor = []
            phone.sent = []
            chat.retry(failed)
            #expect(await finished(chat)?.sendState == .sent)
            #expect(chat.messages.count == 1)
            #expect(await eventually { phone.sent.count == 2 })
            #expect(recipients(phone) == [phone.other.pubkey, phone.me.pubkey])
            #expect(try read(phone.sent[0], as: phone.other).id == first.id, "the same message")
            #expect(try read(phone.sent[1], as: phone.me).id == first.id)
        }
    }

    /// Sent and shown as sent before the own copy goes out, and also without it.
    @Test func aMessage_isSentBeforeItsOwnCopy_andWithoutIt() async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.me.pubkey]
            let (chat, repo) = chat(phone, with: [phone.other])
            var states: [String: DmMessage.SendState?] = [:]
            phone.whileSending = { states[$0] = repo.conversation(chat.conversationKey)?.messages.last?.sendState }
            #expect(await send("dinner?", in: chat)?.sendState == .sent)
            #expect(await eventually { states.count == 2 })
            #expect(states == [phone.other.pubkey: .sending, phone.me.pubkey: .sent])
        }
    }

    @Test func aGroupMessage_isSentOnceOnePersonHasIt() async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.second.pubkey]
            let (chat, _) = chat(phone, with: [phone.other, phone.second])
            #expect(await send("dinner?", in: chat)?.sendState == .sent)
            #expect(await eventually { phone.sent.count == 3 })
            #expect(Set(recipients(phone).prefix(2)) == [phone.other.pubkey, phone.second.pubkey])
            #expect(recipients(phone).last == phone.me.pubkey)

            phone.refusedFor = [phone.other.pubkey, phone.second.pubkey]
            phone.sent = []
            #expect(await send("lunch?", in: chat)?.sendState == .failed)
            #expect(Set(recipients(phone)) == [phone.other.pubkey, phone.second.pubkey], "nobody has it, so no own copy")
        }
    }

    /// Nothing is sent anywhere else instead, where that person wouldn't look.
    @Test func aPersonWithoutKnownRelays_isMissed() async throws {
        try await withPhone { phone in
            phone.forgetRelays(of: phone.other)
            #expect(await send("dinner?", in: chat(phone, with: [phone.other]).chat)?.sendState == .failed)
            #expect(phone.sent.isEmpty)

            #expect(await send("dinner?", in: chat(phone, with: [phone.other, phone.second]).chat)?.sendState == .sent)
            #expect(await eventually { phone.sent.count == 2 })
            #expect(recipients(phone) == [phone.second.pubkey, phone.me.pubkey])
        }
    }

    @Test func aMessageToOneself_isSent() async throws {
        try await withPhone { phone in
            #expect(await send("buy bread", in: chat(phone, with: [phone.me]).chat)?.sendState == .sent)
            #expect(await eventually { recipients(phone) == [phone.me.pubkey] })
        }
    }

    /// There the own copy is the only one, so a relay must have it.
    @Test func aMessageToOneself_isNotSentWithoutARelay() async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.me.pubkey]
            let (chat, _) = chat(phone, with: [phone.me])
            let failed = try #require(await send("buy bread", in: chat))
            #expect(failed.sendState == .failed)
            let kept = await reopened(phone, with: [phone.me]).chat.messages.map(\.sendState)
            #expect(kept == [.failed])

            phone.refusedFor = []
            chat.retry(failed)
            #expect(await finished(chat)?.sendState == .sent)
            try await Task.sleep(for: .milliseconds(300))
            #expect(recipients(phone) == [phone.me.pubkey, phone.me.pubkey] && Set(phone.sent.map(\.id)).count == 1)
            let saved = await reopened(phone, with: [phone.me]).chat.messages
            #expect(saved.map(\.sendState) == [.sent] && saved.first?.giftWrapId == phone.sent.first?.id)
            #expect(await DmStore.shared.loadAll(ownerPubkey: phone.me.pubkey).count == 1, "in place of the one that failed")
        }
    }

    /// Left and opened again while it was on its way: the new screen has a model of its own.
    @Test(arguments: [true, false])
    func aChatOpenedAgain_isToldHowItEnded(isRefused: Bool) async throws {
        try await withPhone { phone in
            if isRefused { phone.refusedFor = [phone.other.pubkey] }
            let (left, repo) = chat(phone, with: [phone.other])
            let open = DmConversationViewModel(keypair: phone.me, participants: [phone.other.pubkey], repo: repo)
            let observer = NotificationCenter.default.addObserver(forName: DmRepository.conversationDidUpdate, object: nil, queue: nil) { note in
                let key = note.userInfo?["conversationKey"] as? String
                MainActor.assumeIsolated { if key == open.conversationKey { open.refresh() } }
            }
            defer { NotificationCenter.default.removeObserver(observer) }
            _ = await send("dinner?", in: left)
            #expect(open.messages.map(\.sendState) == [isRefused ? .failed : .sent])

            // One that fails before there is anything to send, as an upload.
            let id = "pending:photo"
            repo.insertOptimistic(uploading(id, phone), conversationKey: open.conversationKey)
            #expect(open.messages.contains { $0.id == id && $0.sendState == .sending })
            repo.setOptimisticSendState(.failed, tempId: id, conversationKey: open.conversationKey)
            #expect(open.messages.contains { $0.id == id && $0.sendState == .failed })
        }
    }

    private func uploading(_ id: String, _ phone: Phone) -> DmMessage {
        DmMessage(id: id, senderPubkey: phone.me.pubkey, content: "", createdAt: 1, giftWrapId: id, rumorId: "pending-rumor:\(id)",
                  replyToId: nil, participants: [phone.other.pubkey], sendState: .sending)
    }

    // MARK: Trying again

    /// As after closing and opening the app: only what was saved.
    private func reopened(_ phone: Phone, with people: [Keypair], as account: Keypair? = nil) async -> (chat: DmConversationViewModel, repo: DmRepository) {
        let account = account ?? phone.me, repo = DmRepository()
        repo.bind(activePubkey: account.pubkey)
        await repo.hydrateIfNeeded()
        let chat = DmConversationViewModel(keypair: account, participants: people.map(\.pubkey).sorted(), repo: repo)
        chat.refresh()
        return (chat, repo)
    }

    /// Whoever has the gift wrap already doesn't get it twice. Relays drop old ones, so later it's a new one.
    @Test func tryingAgain_sendsTheSameGiftWrapForADay_thenANewOneWithTheSameMessage() async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.other.pubkey]
            let (chat, repo) = chat(phone, with: [phone.other])
            chat.retry(try #require(await send("dinner?", in: chat)))
            var failed = try #require(await finished(chat))
            #expect(await eventually { phone.sent.count == 2 })
            #expect(phone.sent.count == 2 && phone.sent[0].id == phone.sent[1].id)

            let copy = try #require(failed.unsent?.copies[phone.other.pubkey])
            for (age, isSame) in [(DmUnsent.sameCopyFor - 60, true), (DmUnsent.sameCopyFor + 60, false)] {
                failed.unsent?.copies[phone.other.pubkey] = .init(wrap: copy.wrap, at: NostrClock.now() - age)
                #expect(repo.reconcileOptimistic(tempId: failed.id, conversationKey: chat.conversationKey, final: failed))
                let before = phone.sent.count
                chat.retry(failed)
                #expect(await finished(chat)?.sendState == .failed)
                #expect(phone.sent.count == before + 1)
                let last = try #require(phone.sent.last)
                #expect((last.id == phone.sent[0].id) == isSame)
                #expect(try read(last, as: phone.other).id == failed.rumorId)
            }
        }
    }

    @Test func aTapBeforeTheLastTryIsSaved_doesNotLeaveItSending() async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.other.pubkey]
            let (chat, _) = chat(phone, with: [phone.other])
            let failed = try #require(await send("dinner?", in: chat))
            phone.refusedFor = []
            phone.sent = []

            #expect(PrivateDelivery.begin(failed.rumorId, from: failed.senderPubkey))
            chat.retry(failed)
            #expect(chat.messages.last?.sendState == .failed)
            PrivateDelivery.end(failed.rumorId, from: failed.senderPubkey)
            #expect(phone.sent.isEmpty)

            chat.retry(failed)
            #expect(await finished(chat)?.sendState == .sent)
            #expect(recipients(phone).contains(phone.other.pubkey))
        }
    }

    @Test func tryingAgainInAGroup_reachesOnlyThoseWhoMissedIt() async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.second.pubkey]
            let (chat, repo) = chat(phone, with: [phone.other, phone.second])
            let sent = try #require(await send("dinner?", in: chat))
            #expect(sent.sendState == .sent && sent.unsent?.missed == [phone.second.pubkey])
            #expect(await eventually { phone.sent.count == 3 })
            repo.addReaction(conversationKey: chat.conversationKey, targetRumorId: sent.rumorId,
                             reaction: DmReaction(authorPubkey: phone.other.pubkey, emoji: "🍲", timestamp: 1, emojiUrl: nil))

            // Still refused: the line stays.
            phone.sent = []
            chat.retry(sent)
            #expect(await finished(chat)?.unsent?.missed == [phone.second.pubkey])
            #expect(recipients(phone) == [phone.second.pubkey])

            phone.refusedFor = []
            phone.sent = []
            chat.retry(sent)
            // One that comes in while it's on its way stays too.
            repo.addReaction(conversationKey: chat.conversationKey, targetRumorId: sent.rumorId,
                             reaction: DmReaction(authorPubkey: phone.other.pubkey, emoji: "🥧", timestamp: 2, emojiUrl: nil))
            let done = try #require(await finished(chat))
            #expect(done.id == sent.id && done.unsent == nil && chat.messages.count == 1)
            #expect(recipients(phone) == [phone.second.pubkey], "no second own copy")
            #expect(done.reactions.count == 2)
            let saved = await reopened(phone, with: [phone.other, phone.second]).chat.messages
            #expect(saved.map(\.id) == [sent.id])
            #expect(saved.first?.unsent == nil && saved.first?.reactions.count == 2)
        }
    }

    @Test func aFailedMessage_isStillThereAfterClosingTheApp_andWaitsForATap() async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.other.pubkey]
            let failed = try #require(await send("dinner?", in: chat(phone, with: [phone.other]).chat))
            let wrap = try #require(phone.sent.first)
            phone.refusedFor = []
            phone.sent = []

            #expect(await reopened(phone, with: [phone.other], as: phone.second).repo.conversationList().isEmpty)
            let (chat, _) = await reopened(phone, with: [phone.other])
            let kept = try #require(chat.messages.first)
            #expect(kept.id == failed.id && kept.sendState == .failed && kept.content == "dinner?")
            #expect(phone.sent.isEmpty)

            chat.retry(kept)
            #expect(await finished(chat)?.sendState == .sent)
            #expect(phone.sent.first?.id == wrap.id)
            #expect(await reopened(phone, with: [phone.other]).chat.messages.map(\.sendState) == [.sent], "once, not twice")
        }
    }

    /// What is on the phone when the app was closed in the middle.
    @Test func aMessageThatWasOnItsWay_saysWhoHasIt() async throws {
        try await withPhone { phone in
            let people = [phone.other, phone.second], key = DmRepository.conversationKey(participants: (people + [phone.me]).map(\.pubkey))
            func save(_ id: String, rumorId: String, missed: [String], state: DmMessage.SendState) async {
                let rumor = Nip17.buildRumorRaw(senderPubkey: phone.me.pubkey, kind: 14, tags: [], content: id, createdAt: 1)
                await DmStore.shared.save(
                    DmMessage(id: id, senderPubkey: phone.me.pubkey, content: id, createdAt: 1, giftWrapId: id, rumorId: rumorId,
                              replyToId: nil, participants: people.map(\.pubkey), sendState: state,
                              unsent: DmUnsent(rumor: rumor, missed: missed)),
                    replacing: id, ownerPubkey: phone.me.pubkey, conversationKey: key,
                    round: DmStore.round(of: phone.me.pubkey), keepsReactions: false
                )
            }
            await save("pending:nobody", rumorId: "r1", missed: people.map(\.pubkey), state: .sending)
            await save("w2:1", rumorId: "r2", missed: [phone.second.pubkey], state: .sending)
            // Saved under its final id, with the first row still there.
            await save("pending:done", rumorId: "r3", missed: people.map(\.pubkey), state: .sending)
            await save("w3:1", rumorId: "r3", missed: [], state: .sent)
            let messages = await reopened(phone, with: people).chat.messages
            #expect(Dictionary(uniqueKeysWithValues: messages.map { ($0.id, $0.sendState) })
                == ["pending:nobody": .failed, "w2:1": .sent, "w3:1": .sent])
            await DmStore.shared.deleteAllForOwner(phone.me.pubkey)
        }
    }

    /// A sender can write any id into a message. It hides nothing of the member's own.
    @Test func someoneElsesMessageWithTheSameId_hidesNoFailedOne() async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.other.pubkey]
            let failed = try #require(await send("dinner?", in: chat(phone, with: [phone.other]).chat))
            let id = Hex.encode(Schnorr.randomPrivkey())
            await DmStore.shared.save(
                DmMessage(id: "\(id):1", senderPubkey: phone.other.pubkey, content: "hi", createdAt: 1, giftWrapId: id, rumorId: failed.rumorId,
                          replyToId: nil, participants: [phone.other.pubkey]),
                replacing: id, ownerPubkey: phone.me.pubkey, conversationKey: DmRepository.conversationKey(participants: [phone.me.pubkey, phone.other.pubkey]),
                round: DmStore.round(of: phone.me.pubkey), keepsReactions: false
            )
            let shown = await reopened(phone, with: [phone.other]).chat.messages
            #expect(shown.map(\.content) == ["hi", "dinner?"] && shown.last?.sendState == .failed)
        }
    }

    /// Logging out deletes the messages. One still on its way must not come back after that.
    @Test func aMessageSentDuringALogout_isNotSaved() async throws {
        try await withPhone { phone in
            let (chat, _) = chat(phone, with: [phone.other])
            chat.draft = "dinner?"
            chat.send()
            await DmStore.shared.deleteAllForOwner(phone.me.pubkey)
            #expect(await eventually { phone.sent.count == 2 })
            try await Task.sleep(for: .milliseconds(300))
            #expect(await DmStore.shared.loadAll(ownerPubkey: phone.me.pubkey).isEmpty)
        }
    }

    @Test func aMessageSentDuringAnAccountSwitch_isKeptForItsOwnAccount() async throws {
        try await withPhone { phone in
            phone.refusedFor = [phone.other.pubkey]
            let (chat, repo) = chat(phone, with: [phone.other])
            chat.draft = "dinner?"
            chat.send()
            repo.bind(activePubkey: phone.second.pubkey)
            #expect(await eventually { phone.sent.count == 1 })
            try await Task.sleep(for: .milliseconds(300))
            #expect(repo.conversationList().isEmpty)
            #expect(await DmStore.shared.loadAll(ownerPubkey: phone.second.pubkey).isEmpty)
            #expect(await reopened(phone, with: [phone.other]).chat.messages.map(\.sendState) == [.failed])
        }
    }

    /// Otherwise the second would be the same message, and nobody else would see it.
    @Test func theSameWordsTwice_areTwoMessages() async throws {
        try await withPhone { phone in
            let (chat, _) = chat(phone, with: [phone.other])
            for _ in 1...2 { chat.draft = "ok"; chat.send() }
            #expect(await eventually { phone.sent.count == 4 })
            #expect(Set(chat.messages.map(\.rumorId)).count == 2)
        }
    }

    /// The photo is gone after leaving the chat. Nothing empty goes out instead.
    @Test func anUploadThatCantStartOver_sendsNothing() async throws {
        try await withPhone { phone in
            let (chat, repo) = chat(phone, with: [phone.other])
            let id = "pending:photo"
            repo.insertOptimistic(
                DmMessage(id: id, senderPubkey: phone.me.pubkey, content: "", createdAt: 1, giftWrapId: id, rumorId: "pending-rumor:1",
                          replyToId: nil, participants: [phone.other.pubkey], sendState: .failed),
                conversationKey: chat.conversationKey
            )
            chat.refresh()
            chat.retry(try #require(chat.messages.first))
            try await Task.sleep(for: .milliseconds(200))
            #expect(phone.sent.isEmpty && chat.messages.first?.sendState == .failed && chat.sendError == "Upload failed")
        }
    }

    // MARK: The same message in two gift wraps

    @Test func aMessageThatComesAgain_isShownOnce_butAWrongIdHidesNothing() async throws {
        try await withPhone { phone in
            let repo = DmRepository.shared, before = repo.activeAccount
            repo.bind(activePubkey: phone.me.pubkey)
            defer { repo.bind(activePubkey: before) }
            func rumor(_ text: String, id: String? = nil) -> Rumor {
                let real = Nip17.buildRumorRaw(senderPubkey: phone.other.pubkey, kind: 14, tags: [["p", phone.me.pubkey]], content: text, createdAt: 1_700_000_000)
                return Rumor(pubkey: real.pubkey, createdAt: real.createdAt, kind: real.kind, content: text, tags: real.tags, id: id ?? real.id)
            }
            @MainActor func receive(_ rumor: Rumor) async throws -> NostrEvent {
                let wrap = try await Nip17.wrapRumorWithSigner(keypair: phone.other, recipientPubkey: phone.me.pubkey, rumor: rumor)
                await DmGiftWrapIngestor.ingest(event: wrap, relayUrl: "", keypair: phone.me)
                return wrap
            }
            @MainActor func shown() -> [String] {
                repo.conversation(DmRepository.conversationKey(participants: [phone.me.pubkey, phone.other.pubkey]))?.messages.map(\.content).sorted() ?? []
            }
            let real = rumor("dinner?")
            // One with the real one's id comes first, saved by an older version.
            repo.addMessage(
                DmMessage(id: "older", senderPubkey: phone.other.pubkey, content: "not it", createdAt: real.createdAt, giftWrapId: "older",
                          rumorId: real.id, replyToId: nil, participants: [phone.other.pubkey]),
                conversationKey: DmRepository.conversationKey(participants: [phone.me.pubkey, phone.other.pubkey])
            )
            _ = try await receive(real)
            #expect(shown() == ["dinner?", "not it"])
            let again = try await receive(real)
            #expect(shown() == ["dinner?", "not it"])
            _ = try await receive(rumor("not it either", id: real.id))
            #expect(shown() == ["dinner?", "not it", "not it either"])

            // It isn't opened again after a restart.
            let restarted = DmRepository()
            restarted.bind(activePubkey: phone.me.pubkey)
            #expect(restarted.isGiftWrapSeen(again.id))
            await DmStore.shared.deleteAllForOwner(phone.me.pubkey)
        }
    }

    // MARK: Ids that don't match

    /// Another app may calculate the id in another way. What it sends still arrives, with the id
    /// calculated here, and a post that has the other id stays as it was.
    @Test(arguments: [1, Nip22.kindComment, Nip25.kindReaction, Nip17.Kind.chatMessage])
    func aWrongId_losesNothing_andChangesNoOtherPost(kind: Int) async throws {
        try await withPhone { phone in
            let repo = DmRepository.shared, before = repo.activeAccount
            repo.bind(activePubkey: phone.me.pubkey)
            defer { repo.bind(activePubkey: before) }
            let post = await saved(try phone.note(by: phone.second)), mine = await saved(try phone.note(by: phone.me))
            let key = DmRepository.conversationKey(participants: [phone.me.pubkey, phone.other.pubkey])
            let tags: [[String]] = switch kind {
            case Nip17.Kind.chatMessage: [["p", phone.me.pubkey]]
            case Nip25.kindReaction: [["e", mine.id], ["p", phone.me.pubkey], ["k", "1"]]
            default: [["e", mine.id, "", "root", phone.me.pubkey], ["p", phone.me.pubkey]]
            }
            let real = Nip17.buildRumorRaw(senderPubkey: phone.other.pubkey, kind: kind, tags: tags, content: "🍲", createdAt: NostrClock.now() - 30)
            @MainActor func receive(_ id: String) async throws {
                let rumor = Rumor(pubkey: real.pubkey, createdAt: real.createdAt, kind: kind, content: real.content, tags: tags, id: id)
                let wrap = try await Nip17.wrapRumorWithSigner(keypair: phone.other, recipientPubkey: phone.me.pubkey, rumor: rumor)
                let opened = try await Nip17.unwrapGiftWrapWithSigner(keypair: phone.me, giftWrap: wrap)
                #expect(opened == real)
                #expect(try Nip17.unwrapGiftWrap(recipientPrivkey32: try #require(Hex.decode(phone.me.privkey)), giftWrap: wrap) == real)
                await DmGiftWrapIngestor.ingest(event: wrap, relayUrl: "", keypair: phone.me)
                await EventPersistQueue.shared.flush()
            }
            // The second time as it should be: the same one, so it's there once.
            for id in [post.id, real.id] {
                try await receive(id)
                switch kind {
                case Nip17.Kind.chatMessage:
                    #expect(repo.conversation(key)?.messages.map(\.rumorId) == [real.id])
                case Nip25.kindReaction:
                    #expect(EngagementRepository.shared.box(for: mine.id).counts.reactors.filter { $0.pubkey == phone.other.pubkey }.count == 1)
                    #expect(await EventStore.shared.loadEngagement(forTargetIds: [mine.id]).map(\.id) == [real.id])
                default:
                    #expect(await EventStore.shared.loadThreadCache(rootId: mine.id).filter { $0.id != mine.id }.map(\.id) == [real.id])
                }
                if kind != Nip17.Kind.chatMessage { #expect(PrivateInteractionStore.shared.contains(real.id)) }

                #expect(await !PrivateInteractionStore.shared.isPrivate(post.id))
                let kept = await EventStore.shared.eventsByIds([post.id])
                #expect(kept.map(\.content) == [post.content] && kept.first?.sig == post.sig)
                let feed = await EventStore.shared.seedCache(excludingEventIds: PrivateInteractionStore.shared.privateEventIds)
                #expect(feed.contains { $0.id == post.id })
            }
        }
    }

    @Test func theLineUnderAGroupMessage_namesWhoMissedIt() {
        #expect(PrivateDelivery.notDelivered(to: ["Ada"]) == "Not delivered to Ada. Tap to try again.")
        #expect(PrivateDelivery.notDelivered(to: ["Ada", "Ben"]) == "Not delivered to Ada and Ben. Tap to try again.")
        #expect(PrivateDelivery.notDelivered(to: ["Ada", "Ben", "Cleo"]) == "Not delivered to Ada, Ben and Cleo. Tap to try again.")
        #expect(PrivateDelivery.notDelivered(to: ["Ada", "Ben", "Cleo", "Dan"]) == "Not delivered to Ada, Ben and 2 others. Tap to try again.")
        #expect(PrivateDelivery.notDelivered(to: []) == "Not delivered. Tap to try again.")
    }

    // MARK: Reactions to messages

    @Test func aReactionInAChat_comesOffWhenNobodyGetsIt() async throws {
        try await withPhone { phone in
            // This one uses the shared store.
            let repo = DmRepository.shared, before = repo.activeAccount
            phone.knowOwnInbox()
            repo.bind(activePubkey: phone.me.pubkey)
            defer { repo.bind(activePubkey: before) }
            @MainActor func message(with people: [Keypair]) -> (DmConversationViewModel, DmMessage) {
                let chat = DmConversationViewModel(keypair: phone.me, participants: people.map(\.pubkey).sorted())
                let id = Hex.encode(Schnorr.randomPrivkey())
                let message = DmMessage(id: id, senderPubkey: phone.other.pubkey, content: "dinner?", createdAt: 1,
                                        giftWrapId: id, rumorId: "r\(id)", replyToId: nil, participants: chat.participants)
                repo.addMessage(message, conversationKey: chat.conversationKey)
                chat.refresh()
                return (chat, message)
            }

            phone.refusedFor = [phone.other.pubkey]
            let (alone, one) = message(with: [phone.other])
            await alone.react(to: one, picked: .unicode("🍲"))
            #expect(alone.messages.last?.reactions.isEmpty == true)
            #expect(alone.sendError == PrivateDelivery.reactionRemoved)
            #expect(recipients(phone) == [phone.other.pubkey], "no own copy of it either")

            phone.sent = []
            let (group, two) = message(with: [phone.other, phone.second])
            await group.react(to: two, picked: .unicode("🍲"))
            #expect(group.messages.last?.reactions.map(\.authorPubkey) == [phone.me.pubkey])
            #expect(group.sendError == nil, "one person has it")
            #expect(recipients(phone).last == phone.me.pubkey && phone.sent.count == 3)

            // The same reaction a second time: it's there, and stays.
            phone.refusedFor.insert(phone.second.pubkey)
            phone.sent = []
            await group.react(to: two, picked: .unicode("🍲"))
            #expect(group.messages.last?.reactions.count == 1)
            #expect(group.sendError == nil && phone.sent.isEmpty)

            // In a chat with oneself, a relay must have the own copy.
            phone.refusedFor.insert(phone.me.pubkey)
            let (own, note) = message(with: [phone.me])
            await own.react(to: note, picked: .unicode("🍲"))
            #expect(own.messages.last?.reactions.isEmpty == true && own.sendError == PrivateDelivery.reactionRemoved)
            phone.refusedFor.remove(phone.me.pubkey)
            await own.react(to: note, picked: .unicode("🍲"))
            #expect(own.messages.last?.reactions.count == 1)

            // Saved only once somebody has it: here the account is switched while it's on its way.
            let (last, three) = message(with: [phone.other])
            phone.whileSending = { _ in repo.bind(activePubkey: phone.second.pubkey) }
            await last.react(to: three, picked: .unicode("🍲"))
            try await Task.sleep(for: .milliseconds(400))
            let saved = await DmStore.shared.loadAll(ownerPubkey: phone.me.pubkey).map(\.msg)
            #expect(saved.first { $0.id == three.id }?.reactions == [])
            #expect(saved.first { $0.id == two.id }?.reactions.count == 1)
        }
    }

    /// The first try gives the message its final id. A second one, for a person who was missed, keeps it.
    @Test(arguments: [true, false], [true, false])
    func aReactionInTheSameInstantAsTheResult_undoesNothing(isFirstTry: Bool, comesFirst: Bool) async throws {
        try await withPhone { phone in
            let repo = DmRepository(), people = [phone.other.pubkey, phone.second.pubkey]
            repo.bind(activePubkey: phone.me.pubkey)
            let key = DmRepository.conversationKey(participants: people + [phone.me.pubkey])
            let rumor = Nip17.buildRumorRaw(senderPubkey: phone.me.pubkey, kind: 14, tags: [], content: "dinner?", createdAt: 1)
            let wrap = Hex.encode(Schnorr.randomPrivkey()), old = isFirstTry ? "pending:\(wrap)" : "\(wrap):1"
            func message(_ id: String, _ wrap: String, unsent: DmUnsent?, _ state: DmMessage.SendState) -> DmMessage {
                DmMessage(id: id, senderPubkey: phone.me.pubkey, content: "dinner?", createdAt: 1, giftWrapId: wrap, rumorId: rumor.id,
                          replyToId: nil, participants: people, sendState: state, unsent: unsent)
            }
            func save(_ message: DmMessage) async {
                await DmStore.shared.save(message, replacing: isFirstTry ? old : wrap, ownerPubkey: phone.me.pubkey, conversationKey: key,
                                          round: DmStore.round(of: phone.me.pubkey), keepsReactions: false)
            }
            @MainActor func react() {
                let isNew = repo.addReaction(conversationKey: key, targetRumorId: rumor.id,
                                             reaction: DmReaction(authorPubkey: phone.other.pubkey, emoji: "🍲", timestamp: 2, emojiUrl: nil))
                #expect(isNew)
            }
            let before = message(old, isFirstTry ? old : wrap, unsent: DmUnsent(rumor: rumor, missed: [phone.second.pubkey]), .sending)
            repo.insertOptimistic(before, conversationKey: key)
            await save(before)

            let id = "\(wrap):1"
            if comesFirst { react() }
            repo.reconcileOptimistic(tempId: old, conversationKey: key, final: message(id, wrap, unsent: nil, .sent))
            let result = try #require(repo.message(id, in: key))
            let saving = Task { await save(result) }
            if !comesFirst {
                await Task.yield()
                react()
            }
            await saving.value
            try await Task.sleep(for: .milliseconds(400))
            let saved = await DmStore.shared.loadAll(ownerPubkey: phone.me.pubkey).map(\.msg)
            #expect(saved.map(\.id) == [id])
            #expect(saved.first?.sendState == .sent && saved.first?.unsent == nil, "everyone has it")
            #expect(saved.first?.reactions.count == 1)
        }
    }

    /// It has nothing to send yet, so it isn't saved, and has no final id to react to.
    @Test func aReactionToAPhotoStillUploading_savesAndSendsNothing() async throws {
        try await withPhone { phone in
            let repo = DmRepository.shared, before = repo.activeAccount
            repo.bind(activePubkey: phone.me.pubkey)
            defer { repo.bind(activePubkey: before) }
            let chat = DmConversationViewModel(keypair: phone.me, participants: [phone.other.pubkey])
            let photo = uploading("pending:photo", phone)
            repo.insertOptimistic(photo, conversationKey: chat.conversationKey)
            chat.refresh()
            await chat.react(to: photo, picked: .unicode("🍲"))
            #expect(phone.sent.isEmpty && chat.messages.first?.reactions == [] && chat.sendError == nil)

            // Whatever else touches it before it's uploaded.
            repo.addReaction(conversationKey: chat.conversationKey, targetRumorId: photo.rumorId,
                             reaction: DmReaction(authorPubkey: phone.other.pubkey, emoji: "🍲", timestamp: 1, emojiUrl: nil))
            repo.removeReaction(conversationKey: chat.conversationKey, targetRumorId: photo.rumorId, by: phone.other.pubkey, emoji: "🍲")
            try await Task.sleep(for: .milliseconds(400))
            #expect(await DmStore.shared.loadAll(ownerPubkey: phone.me.pubkey).isEmpty)
        }
    }

    // MARK: Reactions to private replies

    private func isReacted(_ reply: NostrEvent, by account: Keypair) -> Bool {
        EngagementRepository.shared.box(for: reply.id).counts.reactors.contains { $0.pubkey == account.pubkey }
    }

    /// A private reply by `author`, to a post that also names `phone.second`.
    private func reply(_ phone: Phone, by author: Keypair, to other: Keypair, isComment: Bool = false, namesAuthor: Bool = true) -> NostrEvent {
        let id = Hex.encode(Schnorr.randomPrivkey()), root = Hex.encode(Schnorr.randomPrivkey())
        let post = NostrEvent(
            id: id, pubkey: namesAuthor ? other.pubkey : "", kind: isComment ? 1111 : 1, createdAt: 1,
            tags: [["p", phone.second.pubkey]] + (isComment ? [["E", root, "", phone.second.pubkey], ["K", "1"], ["P", phone.second.pubkey]] : []),
            content: "", sig: ""
        )
        let tags = Nip22.buildReplyTags(to: post) ?? Nip10.buildReplyTags(replyTo: post)
        #expect(tags.contains { $0.first == "p" && $0[1] == phone.second.pubkey } || isComment)
        let text = "secret \(UUID().uuidString)", at = NostrClock.now() - 30
        return NostrEvent(id: NostrEvent.computeId(pubkey: author.pubkey, createdAt: at, kind: 1, tags: tags, content: text),
                          pubkey: author.pubkey, kind: 1, createdAt: at, tags: tags, content: text, sig: "")
    }

    /// One that also names a third person. On the own reply, "other" is the person it answered.
    @Test(arguments: [true, false], [true, false])
    func aPrivateReaction_goesToTheOtherPersonOnly(isMine: Bool, isComment: Bool) async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            let reply = isMine
                ? reply(phone, by: phone.me, to: phone.other, isComment: isComment)
                : reply(phone, by: phone.other, to: phone.me, isComment: isComment)
            try await PrivateReactionPublisher.react(target: reply, keypair: phone.me, picked: .unicode("🍲"))
            #expect(recipients(phone) == [phone.other.pubkey, phone.me.pubkey])
            #expect(isReacted(reply, by: phone.me))
        }
    }

    @Test(arguments: [true, false])
    func withoutACertainOtherPerson_aPrivateReactionIsNotSent(isComment: Bool) async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            // The post is named without its author, as another app may do.
            let reply = reply(phone, by: phone.me, to: phone.other, isComment: isComment, namesAuthor: false)
            await #expect(throws: PrivateReactionPublisher.SendError.notDelivered) {
                try await PrivateReactionPublisher.react(target: reply, keypair: phone.me, picked: .unicode("🍲"))
            }
            #expect(phone.sent.isEmpty && !isReacted(reply, by: phone.me))
        }
    }

    @Test func aPrivateReaction_comesOffWhenTheOtherPersonCantGetIt() async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            let reply = reply(phone, by: phone.other, to: phone.me)
            PrivateInteractionStore.shared.markPrivate(reply.id, for: phone.me.pubkey)
            phone.refusedFor = [phone.other.pubkey]
            // The way the heart sends it.
            await #expect(throws: ReactionSender.SendError.notDelivered) {
                try await ReactionSender.shared.react(to: reply, keypair: phone.me, picked: .unicode("🍲"))
            }
            #expect(recipients(phone) == [phone.other.pubkey])
            #expect(!isReacted(reply, by: phone.me))

            phone.refusedFor = [phone.me.pubkey]
            try await PrivateReactionPublisher.react(target: reply, keypair: phone.me, picked: .unicode("🍲"))
            #expect(isReacted(reply, by: phone.me), "counts without its own copy")

            // Once more, and nobody would get it: it's there, and nothing says it was removed.
            phone.refusedFor = [phone.other.pubkey, phone.me.pubkey]
            phone.sent = []
            await #expect(throws: ReactionSender.SendError.alreadyReacted) {
                try await ReactionSender.shared.react(to: reply, keypair: phone.me, picked: .unicode("🍲"))
            }
            #expect(isReacted(reply, by: phone.me) && phone.sent.isEmpty)
        }
    }

    // MARK: Whose relays the own copy goes to

    /// Another account's relays are loaded, as after switching to it and back.
    private func loadAnothers(_ phone: Phone) -> String {
        let relay = "wss://another.\(phone.host)", settings = RelaySettingsRepository.shared
        settings.ensureLoaded(pubkey: phone.second.pubkey)
        settings.useDmRelayHere(relay, pubkey: phone.second.pubkey)
        #expect(settings.dmRelays == [relay])
        return relay
    }

    /// `isActive`: false when the member switches to another account while the reaction is on its way.
    @Test(arguments: [true, false])
    func aPrivateReactionsOwnCopy_goesToTheOwnRelays(isActive: Bool) async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            let another = loadAnothers(phone)
            var active = phone.me.pubkey
            phone.whileSending = { if $0 == phone.other.pubkey, !isActive { active = phone.second.pubkey } }
            try await PrivateReactionPublisher.react(
                target: reply(phone, by: phone.other, to: phone.me), keypair: phone.me, picked: .unicode("🍲"),
                logins: RelayLogins(activeAccount: { active })
            )
            #expect(recipients(phone) == [phone.other.pubkey, phone.me.pubkey])
            #expect(phone.sentTo.last == [phone.relay])
            #expect(RelaySettingsRepository.shared.dmRelays == [isActive ? phone.relay : another], "the other account keeps its own")
        }
    }

    /// The own copy of a message, of a reaction to one, and of a private reply. `isActive`: false when the
    /// member switches to another account while it is on its way.
    @Test(arguments: ["message", "note to self", "reaction", "reply"], [true, false])
    func theOwnCopy_leavesTheOtherAccountsRelaysAlone(what: String, isActive: Bool) async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            let another = loadAnothers(phone)
            var active = phone.me.pubkey
            func leave() { if !isActive { active = phone.second.pubkey } }
            let logins = RelayLogins(activeAccount: { active })
            // There the own copy is the only one, so nothing comes before it.
            if what == "note to self" { leave() } else { phone.whileSending = { if $0 == phone.other.pubkey { leave() } } }
            switch what {
            case "reaction":
                let id = Hex.encode(Schnorr.randomPrivkey()), people = [phone.other.pubkey]
                try await DmReactionPublisher.react(
                    message: DmMessage(id: id, senderPubkey: phone.other.pubkey, content: "dinner?", createdAt: 1, giftWrapId: id, rumorId: id,
                                       replyToId: nil, participants: people),
                    participants: people, conversationKey: DmRepository.conversationKey(participants: people + [phone.me.pubkey]),
                    keypair: phone.me, picked: .unicode("🍲"), logins: logins
                )
            case "reply":
                // The switch comes while the other person's relays are looked up.
                phone.whileSending = nil
                phone.forgetList(of: phone.other)
                phone.published = [try Phone.list(of: phone.other, [phone.relay], at: 2)]
                phone.whileLookingUp = leave
                _ = try await PrivateReplyPublisher.send(keypair: phone.me, parent: try phone.note(by: phone.other), content: "me too", logins: logins)
                #expect(!phone.lookups.isEmpty)
            default:
                let repo = DmRepository()
                repo.bind(activePubkey: phone.me.pubkey)
                let person = what == "message" ? phone.other : phone.me
                let chat = DmConversationViewModel(keypair: phone.me, participants: [person.pubkey], repo: repo, logins: logins)
                #expect(await send("dinner?", in: chat)?.sendState == .sent)
            }
            #expect(await eventually { recipients(phone).last == phone.me.pubkey })
            #expect(phone.sentTo.last == [phone.relay])
            #expect(RelaySettingsRepository.shared.dmRelays == [isActive ? phone.relay : another], "the other account keeps its own")
        }
    }

    @Test(arguments: [true, false])
    func aPrivateReceipt_isAskedForOnTheOwnRelays(isActive: Bool) async throws {
        try await withPhone { phone in
            let zap = try Zap(sats: 21, invoice: MadeUpInvoice.make(amount: "210n")), own = "wss://own.example.com"
            defer { zap.close() }
            try zap.knowSendersRelays()
            zap.saveOwnMessageRelays([own])
            RelaySettingsRepository.shared.ensureLoaded(pubkey: zap.me.pubkey)
            RelaySettingsRepository.shared.useDmRelayHere(own, pubkey: zap.me.pubkey)
            let another = loadAnothers(phone)
            PrivateInteractionStore.shared.markPrivate(zap.eventId, for: zap.me.pubkey)
            let active = isActive ? zap.me.pubkey : phone.second.pubkey
            guard case .success = await zap.send(logins: RelayLogins(activeAccount: { active })) else { Issue.record("not sent"); return }
            let relays = try zap.receiptRelays()
            #expect(relays.contains(own) && !relays.contains(another))
            #expect(RelaySettingsRepository.shared.dmRelays == [isActive ? own : another], "the other account keeps its own")
        }
    }

    // MARK: Answers to the own private reply

    /// What `other` or the member wrote publicly, saved as after seeing it in the feed.
    private func saved(_ post: NostrEvent) async -> NostrEvent {
        await EventStore.shared.persist([post])
        return post
    }

    private func comment(_ phone: Phone, by author: Keypair) throws -> NostrEvent {
        let root = Hex.encode(Schnorr.randomPrivkey())
        return try NostrEvent.sign(
            privkey32: Hex.decode(author.privkey) ?? Data(), pubkey: author.pubkey, kind: 1111, createdAt: NostrClock.now() - 60,
            tags: [["E", root, "", phone.second.pubkey], ["K", "1"], ["P", phone.second.pubkey], ["e", root, "", phone.second.pubkey], ["k", "1"], ["p", phone.second.pubkey]],
            content: "dinner"
        )
    }

    @Test(arguments: [true, false])
    func anAnswerToTheOwnPrivateReply_goesToTheSamePerson(isComment: Bool) async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            let post = isComment ? try comment(phone, by: phone.other) : try phone.note(by: phone.other)
            var answered = await saved(post)
            for text in ["one", "two", "three"] {
                phone.sent = []
                answered = try await PrivateReplyPublisher.send(keypair: phone.me, parent: answered, content: text)
                #expect(recipients(phone) == [phone.other.pubkey, phone.me.pubkey], "\(text)")
                let theirs = try read(try #require(phone.sent.first), as: phone.other)
                #expect(theirs.id == answered.id && theirs.content == text)
                #expect(theirs.tags.contains { $0.first == "p" && $0.dropFirst().first == phone.other.pubkey }, "so their app tells them")
            }
            phone.sent = []
            try await PrivateReactionPublisher.react(target: answered, keypair: phone.me, picked: .unicode("🍲"))
            #expect(recipients(phone) == [phone.other.pubkey, phone.me.pubkey], "a reaction too")
        }
    }

    /// What a comment can be under. The last two have another comment above them.
    enum Under: CaseIterable { case post, article, page, answerUnderPost, answerUnderArticle }

    /// A public comment by `author`, and what is above it in its thread, top first.
    private func comment(_ phone: Phone, by author: Keypair, under: Under) throws -> (comment: NostrEvent, above: [NostrEvent]) {
        func signed(_ account: Keypair, _ kind: Int, _ tags: [[String]], ago: Int) throws -> NostrEvent {
            try NostrEvent.sign(privkey32: Hex.decode(account.privkey) ?? Data(), pubkey: account.pubkey, kind: kind,
                                createdAt: NostrClock.now() - ago, tags: tags, content: "dinner \(UUID().uuidString)")
        }
        let someone = phone.second, relay = "wss://one.example.com"
        func top(_ under: Under) throws -> (tags: [[String]], above: [NostrEvent]) {
            switch under {
            case .post, .answerUnderPost:
                let post = try signed(someone, 1, [], ago: 90)
                return ([["E", post.id, relay, someone.pubkey], ["K", "1"], ["P", someone.pubkey],
                         ["e", post.id, relay, someone.pubkey], ["k", "1"], ["p", someone.pubkey]], [post])
            case .article, .answerUnderArticle:
                // Some apps name the article's id too, in both forms.
                let address = "30023:\(someone.pubkey):soup", id = Hex.encode(Schnorr.randomPrivkey())
                return ([["A", address, relay], ["E", id, relay, someone.pubkey], ["K", "30023"], ["P", someone.pubkey],
                         ["a", address, relay], ["e", id, relay, someone.pubkey], ["k", "30023"], ["p", someone.pubkey]], [])
            case .page:
                let page = "https://example.com/soup"
                return ([["I", page], ["K", "web"], ["i", page], ["k", "web"]], [])
            }
        }
        let (tags, above) = try top(under)
        guard under == .answerUnderPost || under == .answerUnderArticle else {
            return (try signed(author, Nip22.kindComment, tags, ago: 60), above)
        }
        let first = try signed(someone, Nip22.kindComment, tags, ago: 75)
        return (try signed(author, Nip22.kindComment, try #require(Nip22.buildReplyTags(to: first)), ago: 60), above + [first])
    }

    /// Apps show a private note under a comment, and don't show a private comment.
    @Test(arguments: Under.allCases)
    func aPrivateAnswerToAComment_isANote_underThatComment(under: Under) async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            let (comment, above) = try self.comment(phone, by: phone.other, under: under)
            await EventStore.shared.persist(above + [comment])
            // Open while it's sent, from the top of what's on this phone.
            let thread = ThreadViewModel(seedEventId: (above.first ?? comment).id, authorHint: nil, keypair: phone.me)
            for post in above + [comment] { thread.insertStructural(post) }

            let vm = ComposeViewModel(keypair: phone.me, mode: .reply(parent: comment, root: nil))
            vm.content = "me too"
            // The same answer, public: a comment.
            #expect(vm.determineKind() == Nip22.kindComment)
            #expect(vm.buildBaseTags(kind: vm.determineKind(), materializedContent: vm.content).contains { ["E", "A", "I"].contains($0.first) })
            vm.togglePrivate()
            vm.publishNow()
            #expect(await eventually { vm.publishedEventId != nil })
            #expect(recipients(phone) == [phone.other.pubkey, phone.me.pubkey])

            for (wrap, account) in zip(phone.sent, [phone.other, phone.me]) {
                let rumor = try read(wrap, as: account)
                #expect(rumor.kind == 1 && rumor.id == vm.publishedEventId && rumor.content == "me too")
                let link = ["e", comment.id, "", "", phone.other.pubkey]
                var start = rumor.tags.filter { $0.first == "e" }.map { [$0[0], $0[1], "", $0[3], $0.count > 4 ? $0[4] : ""] }
                if let post = above.first, under == .post || under == .answerUnderPost {
                    #expect(start.first == ["e", post.id, "", "root", phone.second.pubkey])
                    start.removeFirst()
                    #expect(start == [link.replacing(3, with: "reply")])
                } else {
                    #expect(start == [link.replacing(3, with: "root")], "only the comment")
                }
                #expect(rumor.tags.filter { $0.first == "p" } == [["p", phone.other.pubkey]])
                #expect(!rumor.tags.contains { ["E", "A", "I", "K", "P", "a", "i", "k"].contains($0.first) })
            }

            let id = try #require(vm.publishedEventId)
            @MainActor func depth(_ id: String, in thread: ThreadViewModel) -> Int? { thread.nestedReplies.first { $0.id == id }?.depth }
            #expect(await eventually { thread.rebuildSlices(); return depth(id, in: thread) != nil })
            let saved = try #require(await EventStore.shared.eventsByIds([id]).first)
            #expect(Nip10.replyTarget(of: saved) == comment.id)
            // Right under the comment, or first when the thread starts with the comment.
            let expected = above.isEmpty ? 0 : try #require(depth(comment.id, in: thread)) + 1
            #expect(depth(id, in: thread) == expected)
            #expect(PrivateInteractionStore.shared.contains(id))

            // Opened again from the answer, with only what's saved.
            let again = ThreadViewModel(seedEventId: id, authorHint: nil, keypair: phone.me)
            await again.seedFromCache()
            again.rebuildSlices()
            #expect(depth(id, in: again) != nil && again.nestedReplies.first { $0.id == id }?.row.isPrivate == true)
            #expect(again.rootEvent?.id == (under == .post || under == .answerUnderPost ? above.first?.id : comment.id))
        }
    }

    /// One sent before is saved as a note with the tags of a comment.
    @Test func anAnswerToAnOlderPrivateAnswerToAComment_keepsItsStart_andItsPerson() async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            let (comment, above) = try self.comment(phone, by: phone.other, under: .answerUnderPost)
            let tags = try #require(Nip22.buildReplyTags(to: comment)), at = NostrClock.now() - 30
            let older = await saved(NostrEvent(
                id: NostrEvent.computeId(pubkey: phone.me.pubkey, createdAt: at, kind: Nip22.kindComment, tags: tags, content: "one"),
                pubkey: phone.me.pubkey, kind: 1, createdAt: at, tags: tags, content: "one", sig: ""
            ))
            _ = try await PrivateReplyPublisher.send(keypair: phone.me, parent: older, content: "two")
            #expect(recipients(phone) == [phone.other.pubkey, phone.me.pubkey])
            let rumor = try read(try #require(phone.sent.first), as: phone.other)
            #expect(rumor.kind == 1)
            #expect(rumor.tags.filter { $0.first == "e" }.map { [$0[1], $0[3]] } == [[above[0].id, "root"], [older.id, "reply"]])
            #expect(rumor.tags.contains { $0.first == "p" && $0.dropFirst().first == phone.other.pubkey }, "so their app tells them")
        }
    }

    /// The composer leaves out who is named already, and adds everyone else who is mentioned.
    @Test func someoneMentionedInAPrivateAnswerToAComment_isNamed() async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            let (comment, _) = try self.comment(phone, by: phone.other, under: .post)
            let vm = ComposeViewModel(keypair: phone.me, mode: .reply(parent: comment, root: nil))
            vm.content = "ask nostr:\(try #require(Hex.decode(phone.second.pubkey).flatMap { Nip19.npubEncode(pubkey: Array($0)) }))"
            vm.togglePrivate()
            vm.publishNow()
            #expect(await eventually { vm.publishedEventId != nil })
            #expect(recipients(phone) == [phone.other.pubkey, phone.me.pubkey], "named, but it isn't sent to them")
            let rumor = try read(try #require(phone.sent.first), as: phone.other)
            #expect(Set(rumor.tags.filter { $0.first == "p" }.map { $0[1] }) == [phone.other.pubkey, phone.second.pubkey])
        }
    }

    /// The reply before it isn't on this phone, so nothing says whom that one went to.
    @Test func withoutACertainOtherPerson_anAnswerIsNotSent_andKeepsItsText() async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            let first = try await PrivateReplyPublisher.send(
                keypair: phone.me, parent: await saved(try phone.note(by: phone.other)), content: "one"
            )
            let second = try await PrivateReplyPublisher.send(keypair: phone.me, parent: first, content: "two")
            await EventStore.shared.remove(id: first.id)
            phone.sent = []

            let vm = ComposeViewModel(keypair: phone.me, mode: .reply(parent: second, root: nil))
            vm.content = "three"
            #expect(vm.isPrivate && vm.isPrivateLocked)
            vm.publishNow()
            #expect(await eventually { vm.lastError != nil && !vm.isPublishing })
            #expect(vm.lastError == ComposeViewModel.privateReplyRecipientUnknownMessage)
            #expect(vm.content == "three" && vm.publishedEventId == nil)
            #expect(phone.sent.isEmpty)
            await #expect(throws: PrivateReactionPublisher.SendError.notDelivered) {
                try await PrivateReactionPublisher.react(target: second, keypair: phone.me, picked: .unicode("🍲"))
            }
            #expect(phone.sent.isEmpty)
        }
    }

    /// A private note under the own public post never had another reader.
    @Test func aPrivateAnswerToTheOwnPublicPost_staysWithTheMember() async throws {
        try await withPhone { phone in
            phone.knowOwnInbox()
            let post = await saved(try phone.note(by: phone.me))
            let first = try await PrivateReplyPublisher.send(keypair: phone.me, parent: post, content: "one")
            _ = try await PrivateReplyPublisher.send(keypair: phone.me, parent: first, content: "two")
            #expect(!phone.sent.isEmpty && Set(recipients(phone)) == [phone.me.pubkey])
        }
    }

    // MARK: Private replies

    /// Closing the app while the own copy is on its way must not lose the reply.
    @Test func aPrivateReply_isSavedBeforeItsOwnCopyGoesOut() async throws {
        try await withPhone { phone in
            var wasSaved: Bool?
            phone.whileSending = { person in
                guard person == phone.me.pubkey, let box = ObjectBoxSetup.store?.box(for: EventEntity.self) else { return }
                wasSaved = (try? box.query { EventEntity.content == "me too, saved" }.build().findFirst()) != nil
            }
            let reply = try await PrivateReplyPublisher.send(
                keypair: phone.me, parent: try phone.note(by: phone.other), content: "me too, saved"
            )
            #expect(wasSaved == true)
            #expect(PrivateInteractionStore.shared.contains(reply.id))
            await EventStore.shared.remove(id: reply.id)
        }
    }
}

private extension [String] {
    func replacing(_ index: Int, with text: String) -> [String] {
        var copy = self
        copy[index] = text
        return copy
    }
}
