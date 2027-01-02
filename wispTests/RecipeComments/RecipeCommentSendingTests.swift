import Foundation
import Testing
@testable import wisp

/// What a reply to a recipe sends, and when it counts as sent. All events are made up and
/// nothing is published.
@MainActor
struct RecipeCommentSendingTests {
    private static let cook = String(repeating: "c", count: 64)
    private static let relay = "wss://relay.example.com"

    private func account() throws -> Keypair {
        let key = Schnorr.randomPrivkey()
        return Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: key)))
    }

    private func recipe(
        _ dTag: String = "pasta", content: String = "## Ingredients\n\n- pasta\n\n## Directions\n\n1. Boil.",
        relay: String? = RecipeCommentSendingTests.relay
    ) -> NostrEvent {
        NostrEvent(
            id: String(repeating: "e", count: 64), pubkey: Self.cook, kind: 30023, createdAt: 100,
            tags: [["d", dTag], ["title", "Pasta"], ["t", "zapcooking"]] + (relay.map { [["relay", $0]] } ?? []),
            content: content, sig: String(repeating: "0", count: 128)
        )
    }

    private func expected(_ recipe: NostrEvent, _ dTag: String = "pasta") -> [[String]] {
        let address = "30023:\(Self.cook):\(dTag)"
        return [
            ["A", address, Self.relay], ["K", "30023"], ["P", Self.cook, Self.relay],
            ["a", address, Self.relay], ["k", "30023"], ["p", Self.cook, Self.relay],
            ["e", recipe.id, Self.relay, Self.cook],
        ]
    }

    private func composer(_ parent: NostrEvent, on: Bool = true, text: String = "nice") throws -> ComposeViewModel {
        let vm = ComposeViewModel(keypair: try account(), mode: .reply(parent: parent, root: nil))
        vm.recipeComments = on
        vm.content = text
        return vm
    }

    private func sent(_ vm: ComposeViewModel) -> (kind: Int, tags: [[String]]) {
        let kind = vm.determineKind()
        return (kind, vm.buildBaseTags(kind: kind, materializedContent: vm.content).filter { $0.first != "client" })
    }

    // MARK: - What is sent

    @Test func aReplyToARecipe_isACommentWithTheWebsitesTags() throws {
        for dTag in ["pasta", "https://example.com/pasta?a=b"] {
            let recipe = recipe(dTag)
            let vm = try composer(recipe)
            #expect(sent(vm).kind == 1111)
            #expect(sent(vm).tags == expected(recipe, dTag))
            #expect(vm.isRecipeReply)
        }
    }

    @Test func withoutARelay_theTagsAreShorter() throws {
        let tags = try #require(Nip22.buildRecipeCommentTags(on: recipe(relay: nil)))
        #expect(tags[0] == ["A", "30023:\(Self.cook):pasta"])
        #expect(tags[6] == ["e", String(repeating: "e", count: 64), "", Self.cook])
        // The members' relay is never written into a public comment.
        let pantry = try #require(Nip22.buildRecipeCommentTags(on: recipe(relay: "wss://pantry.zap.cooking")))
        #expect(pantry == tags)
    }

    @Test func aReplyToAComment_keepsTheRecipe_andNamesTheComment() throws {
        let root = expected(recipe())
        let comment = NostrEvent(
            id: String(repeating: "f", count: 64), pubkey: String(repeating: "a", count: 64), kind: 1111, createdAt: 200,
            tags: root, content: "nice", sig: String(repeating: "0", count: 128)
        )
        let vm = try composer(comment)
        #expect(sent(vm).kind == 1111)
        #expect(Array(sent(vm).tags.prefix(3)) == Array(root.prefix(3)))
        let parent = sent(vm).tags.dropFirst(3)
        #expect(parent.contains { $0.prefix(2) == ["e", comment.id] })
        #expect(parent.contains(["k", "1111"]))
        #expect(parent.contains { $0.prefix(2) == ["p", comment.pubkey] })
        #expect(!vm.isRecipeReply)
    }

    @Test func repliesToOtherPostsAndArticles_doNotChange_norAnyWhileSwitchedOff() throws {
        let note = NostrEvent(id: "n", pubkey: Self.cook, kind: 1, createdAt: 1, tags: [], content: "hi", sig: "s")
        for parent in [note, recipe(content: "Just an article about pasta.")] {
            let on = sent(try composer(parent)), off = sent(try composer(parent, on: false))
            #expect(on.kind == 1)
            #expect(on.tags == off.tags)
        }
        #expect(sent(try composer(recipe(), on: false)).kind == 1)
        #expect(!ComposeViewModel(keypair: try account(), mode: .new).recipeComments)
    }

    @Test func aSavedComment_goesToTheSameRecipe() throws {
        let recipe = recipe("https://example.com/pasta?a=b")
        let first = sent(try composer(recipe))
        let vm = ComposeViewModel(keypair: try account())
        vm.recipeComments = true
        vm.loadDraft(Nip37.Draft(
            dTag: "draft-1", innerKind: first.kind, content: "nice", tags: first.tags, createdAt: 1, wrapperEventId: "w"
        ))
        #expect(sent(vm).kind == 1111)
        #expect(sent(vm).tags == first.tags)
        #expect(vm.isRecipeReply)
    }

    // MARK: - Private replies

    @Test func aPrivateReply_isNeverAPublicComment() throws {
        let vm = try composer(recipe())
        vm.togglePrivate()
        #expect(vm.publishRoute == .privateReply)
    }

    /// The mark is inside the encrypted part. A draft without one is older, so it opens as private too.
    @Test func aSavedAnswer_opensWithItsSwitch() throws {
        for (on, tags, mark) in [
            (true, expected(recipe()), true), (true, expected(recipe()), nil), (true, expected(recipe()), false),
            (false, [["e", "n", "", "reply"], ["p", Self.cook]], true),
        ] as [(Bool, [[String]], Bool?)] {
            let vm = ComposeViewModel(keypair: try account())
            vm.recipeComments = on
            vm.loadDraft(Nip37.Draft(
                dTag: "d", innerKind: on ? 1111 : 1, content: "secret", tags: tags,
                createdAt: 1, wrapperEventId: "w", privateReply: mark
            ))
            #expect(vm.isPrivate == (mark != false))
            #expect((vm.publishRoute == .privateReply) == (mark != false))
        }
    }

    @Test func textTypedBeforeTurningPrivateOn_doesNotComeBackAsAPublicReply() throws {
        let keypair = try account(), parent = recipe()
        let vm = ComposeViewModel(keypair: keypair, mode: .reply(parent: parent, root: nil))
        vm.content = "secret"
        vm.writeLocalAutosave()
        #expect(ComposeViewModel(keypair: keypair, mode: .reply(parent: parent, root: nil)).content == "secret")
        vm.togglePrivate()
        vm.flushLocalAutosave()
        #expect(ComposeViewModel(keypair: keypair, mode: .reply(parent: parent, root: nil)).content.isEmpty)
    }

    // MARK: - When it counts as sent

    /// Relays that do as told.
    private final class Relays {
        var takes = true
        var published: [NostrEvent] = []
        var signed = 0

        @MainActor func sender() -> RecipeCommentSender {
            let sender = RecipeCommentSender()
            sender.publish = { event, relays, onAccept in
                self.published.append(event)
                if self.takes, let first = relays.first { onAccept(first) }
            }
            let sign = sender.sign
            sender.sign = { comment, tags, createdAt in
                self.signed += 1
                return try await sign(comment, tags, createdAt)
            }
            return sender
        }
    }

    private func comment(_ keypair: Keypair, _ text: String = "nice", hint: String = RecipeCommentSendingTests.relay, bits: Int? = nil)
        -> RecipeCommentSender.Comment {
        RecipeCommentSender.Comment(
            keypair: keypair, kind: 1111, tags: Nip22.buildRecipeCommentTags(on: recipe(relay: hint))!, content: text,
            relays: ["wss://one.example.com", "wss://two.example.com"], powDifficulty: bits
        )
    }

    private func isSent(_ outcome: RecipeCommentSender.Outcome) -> Bool {
        if case .sent = outcome { return true }
        return false
    }

    @Test func itCountsAsSent_onlyOnceARelayTakesIt() async throws {
        let relays = Relays(), keypair = try account()
        let sender = relays.sender()
        relays.takes = false
        #expect(!isSent(await sender.send(comment(keypair))))
        relays.takes = true
        #expect(isSent(await sender.send(comment(keypair))))
    }

    @Test func oneRelayIsEnough_whileAnotherIsStillWaiting() async throws {
        let sender = RecipeCommentSender()
        sender.publish = { _, relays, onAccept in
            onAccept(relays[0])
            try? await Task.sleep(for: .seconds(60))
        }
        let started = ContinuousClock.now
        #expect(isSent(await sender.send(comment(try account()))))
        #expect(ContinuousClock.now - started < .seconds(20))
    }

    @Test func tryingAgain_sendsTheSameComment_evenWithAnotherRelayHint() async throws {
        let relays = Relays(), keypair = try account()
        let sender = relays.sender()
        relays.takes = false
        _ = await sender.send(comment(keypair))
        relays.takes = true
        _ = await sender.send(comment(keypair, hint: "wss://other.example.com"))
        #expect(relays.published.count == 2)
        #expect(Set(relays.published.map(\.id)).count == 1)
        #expect(relays.signed == 1)
        // Once it's sent, the same words again are a new comment.
        _ = await sender.send(comment(keypair))
        #expect(relays.signed == 2)
    }

    @Test func otherWordsOrAnotherAccount_makeANewComment() async throws {
        let relays = Relays(), keypair = try account()
        let sender = relays.sender()
        relays.takes = false
        _ = await sender.send(comment(keypair))
        _ = await sender.send(comment(keypair, "very nice"))
        _ = await sender.send(comment(try account(), "very nice"))
        #expect(Set(relays.published.map(\.id)).count == 3)
    }

    @Test func aRefusedSignature_isNotSent() async throws {
        let relays = Relays()
        let sender = relays.sender()
        sender.sign = { _, _, _ in throw CancellationError() }
        #expect(!isSent(await sender.send(comment(try account()))))
        #expect(relays.published.isEmpty)
    }

    // MARK: - Proof of work

    @Test func proofOfWork_isDoneFirst_andKeptForTheNextTry() async throws {
        let relays = Relays(), keypair = try account()
        let sender = relays.sender()
        relays.takes = false
        var steps: [Int?] = []
        _ = await sender.send(comment(keypair, bits: 8)) { steps.append($0) }
        #expect(steps.first == 0)
        #expect(steps.last! == nil)
        let event = try #require(relays.published.first)
        #expect(event.tags.contains { $0.first == "nonce" })
        #expect(Nip13.verifyDifficulty(event) >= 8)
        relays.takes = true
        #expect(isSent(await sender.send(comment(keypair, bits: 8))))
        #expect(relays.published.last?.id == event.id)
    }

    @Test func stoppingTheProofOfWork_signsAndSendsNothing() async throws {
        let relays = Relays(), keypair = try account()
        let sender = relays.sender()
        let sending = Task { await sender.send(comment(keypair, bits: 200)) }
        while !sender.isMining { await Task.yield() }
        sender.stopMining()
        guard case .stopped = await sending.value else { Issue.record("not stopped"); return }
        #expect(relays.signed == 0)
        #expect(relays.published.isEmpty)
        #expect(!sender.isMining)
    }
}
