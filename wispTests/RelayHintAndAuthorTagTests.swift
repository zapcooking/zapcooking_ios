import Foundation
import Testing
@testable import wisp

/// Unit tests covering the Sidecar PR #754 / ZapCooking Web PR #1055 relay-hint
/// and referenced-author pubkey alignment across NIP-10, NIP-18, NIP-22, NIP-25,
/// NIP-53, NIP-37 draft reload, share URIs, and outbox publish routing.
struct RelayHintAndAuthorTagTests {

    private static let rootId = String(repeating: "1", count: 64)
    private static let parentId = String(repeating: "2", count: 64)
    private static let rootPubkey = String(repeating: "a", count: 64)
    private static let parentPubkey = String(repeating: "b", count: 64)
    private static let otherPubkey = String(repeating: "c", count: 64)
    private static let selfPubkey = String(repeating: "d", count: 64)

    private static let keypair = Keypair(
        privkey: String(repeating: "0", count: 64),
        pubkey: selfPubkey
    )

    private static func makeEvent(
        id: String = parentId,
        pubkey: String = parentPubkey,
        kind: Int = 1,
        tags: [[String]] = [],
        content: String = "hello"
    ) -> NostrEvent {
        NostrEvent(
            id: id,
            pubkey: pubkey,
            kind: kind,
            createdAt: 1_700_000_000,
            tags: tags,
            content: content,
            sig: String(repeating: "0", count: 128)
        )
    }

    // MARK: - 1. RelayUrlValidator public hint validation

    @Test func sanitizePublicHint_acceptsValidPublicWssAndNormalizes() {
        #expect(RelayUrlValidator.sanitizePublicHint("wss://relay.primal.net") == "wss://relay.primal.net")
        #expect(RelayUrlValidator.sanitizePublicHint("WSS://RELAY.PRIMAL.NET/") == "wss://relay.primal.net")
        #expect(RelayUrlValidator.sanitizePublicHint("  wss://nos.lol/  ") == "wss://nos.lol")
        #expect(RelayUrlValidator.sanitizePublicHint("wss://nostr.wine/inbox") == "wss://nostr.wine/inbox")
    }

    @Test func sanitizePublicHint_rejectsPrivateAndInvalidRelays() {
        let rejected = [
            "",
            "   ",
            "wss://pantry.zap.cooking",
            "wss://pantry.zap.cooking/",
            "WSS://PANTRY.ZAP.COOKING/relay",
            "ws://relay.primal.net",
            "http://relay.primal.net",
            "https://relay.primal.net",
            "wss://abcdef1234567890.onion",
            "wss://localhost",
            "wss://127.0.0.1",
            "wss://10.0.0.1",
            "wss://192.168.1.5",
            "wss://relay.local",
            "wss://relay.internal",
            "wss://relay.lan",
            "wss://relay.home.arpa",
            "wss://relay",
            "wss://relay.primal.net:443",
            "wss://relay.primal.net:8080",
            "wss://user:pass@relay.primal.net",
            "relay.primal.net"
        ]
        for url in rejected {
            #expect(RelayUrlValidator.sanitizePublicHint(url) == nil, "Expected rejection for \(url)")
        }
    }

    @Test func firstPublicHint_skipsPrivateAndInvalidCandidates() {
        let picked = RelayUrlValidator.firstPublicHint(in: [
            "wss://pantry.zap.cooking",
            "http://bad.example.com",
            "wss://localhost",
            "wss://relay.primal.net/",
            "wss://nos.lol"
        ])
        #expect(picked == "wss://relay.primal.net")

        let none = RelayUrlValidator.firstPublicHint(in: [
            "wss://pantry.zap.cooking",
            "ws://nos.lol"
        ])
        #expect(none == "")
    }

    // MARK: - 2. RelayHintResolver priority & bounded timeout

    @Test func selectHint_prefersAuthorWriteOverObserved_andSkipsPrivate() {
        let picked = RelayHintResolver.selectHint(
            authorWriteRelays: ["wss://pantry.zap.cooking", "wss://relay.primal.net/"],
            observedRelays: ["wss://nos.lol"]
        )
        #expect(picked == "wss://relay.primal.net")

        let fallback = RelayHintResolver.selectHint(
            authorWriteRelays: ["wss://pantry.zap.cooking"],
            observedRelays: ["wss://pantry.zap.cooking", "wss://nos.lol/"]
        )
        #expect(fallback == "wss://nos.lol")

        let empty = RelayHintResolver.selectHint(
            authorWriteRelays: ["wss://pantry.zap.cooking"],
            observedRelays: ["wss://pantry.zap.cooking", "http://bad.example"]
        )
        #expect(empty == "")
    }

    @Test @MainActor func resolveHint_usesCacheWithoutFetching_andRespectsTimeoutOnMiss() async {
        // Cache hit: never invokes fetchWrites.
        final class Counter: @unchecked Sendable { var calls = 0 }
        let hitCounter = Counter()
        let cached = await RelayHintResolver.resolveHint(
            authorPubkey: Self.parentPubkey,
            observedRelays: ["wss://nos.lol"],
            timeout: 0.5,
            cachedWrites: { _ in ["wss://relay.primal.net"] },
            fetchWrites: { _ in
                hitCounter.calls += 1
                return ["wss://purplepag.es"]
            }
        )
        #expect(cached == "wss://relay.primal.net")
        #expect(hitCounter.calls == 0)

        // Cache miss with empty write list (e.g. read-only NIP-65): falls back to observed.
        let readOnlyFallback = await RelayHintResolver.resolveHint(
            authorPubkey: Self.parentPubkey,
            observedRelays: ["wss://nos.lol"],
            timeout: 0.5,
            cachedWrites: { _ in nil },
            fetchWrites: { _ in [] }
        )
        #expect(readOnlyFallback == "wss://nos.lol")

        // Cache miss with slow fetch exceeding timeout: falls back to observed promptly.
        let timedOut = await RelayHintResolver.resolveHint(
            authorPubkey: Self.parentPubkey,
            observedRelays: ["wss://nos.lol"],
            timeout: 0.05,
            cachedWrites: { _ in nil },
            fetchWrites: { _ in
                try? await Task.sleep(nanoseconds: 500_000_000)
                return ["wss://relay.primal.net"]
            }
        )
        #expect(timedOut == "wss://nos.lol")

        // Non-hex / empty pubkey skips fetchWrites and uses observed relay.
        let nonHexCounter = Counter()
        let nonHex = await RelayHintResolver.resolveHint(
            authorPubkey: "shortpk",
            observedRelays: ["wss://nos.lol"],
            timeout: 0.5,
            cachedWrites: { _ in nil },
            fetchWrites: { _ in
                nonHexCounter.calls += 1
                return ["wss://relay.primal.net"]
            }
        )
        #expect(nonHex == "wss://nos.lol")
        #expect(nonHexCounter.calls == 0)
    }

    @Test @MainActor func relayListRepository_cachedStrictWriteRelays_excludesReadOnlyRelays() throws {
        let key = Schnorr.randomPrivkey()
        let uniquePk = Hex.encode(try Schnorr.xonlyPubkey(privkey32: key))
        defer { UserDefaults.standard.removeObject(forKey: "relaylist_\(uniquePk)") }
        let nip65 = try NostrEvent.sign(
            privkey32: key, pubkey: uniquePk,
            kind: 10002,
            createdAt: 2_000_000_000,
            tags: [
                ["r", "wss://read-only.example.com", "read"],
                ["r", "wss://write-only.example.com", "write"],
                ["r", "wss://both.example.com"]
            ],
            content: ""
        )
        RelayListRepository.shared.ingest(nip65)
        let strictWrites = RelayListRepository.shared.cachedStrictWriteRelays(uniquePk) ?? []
        #expect(strictWrites.contains("wss://write-only.example.com"))
        #expect(strictWrites.contains("wss://both.example.com"))
        #expect(!strictWrites.contains("wss://read-only.example.com"))
    }

    // MARK: - 3. NIP-10 replies (kind 1)

    @Test func nip10_directReply_emitsRootMarkerWithSanitizedHintAndAuthorPubkey() {
        let parent = Self.makeEvent(id: Self.parentId, pubkey: Self.parentPubkey)
        let tags = Nip10.buildReplyTags(replyTo: parent, relayHint: "wss://relay.primal.net/")
        #expect(tags.contains(["e", Self.parentId, "wss://relay.primal.net", "root", Self.parentPubkey]))
        #expect(tags.contains(["p", Self.parentPubkey]))

        let privateTags = Nip10.buildReplyTags(replyTo: parent, relayHint: "wss://pantry.zap.cooking")
        #expect(privateTags.contains(["e", Self.parentId, "", "root", Self.parentPubkey]))
    }

    @Test func nip10_nestedReply_preservesValidUpstreamRootHintAndAuthor() {
        let parent = Self.makeEvent(
            id: Self.parentId,
            pubkey: Self.parentPubkey,
            tags: [
                ["e", Self.rootId, "wss://nos.lol/", "root", Self.rootPubkey],
                ["p", Self.rootPubkey]
            ]
        )
        let tags = Nip10.buildReplyTags(
            replyTo: parent,
            relayHint: "wss://relay.primal.net",
            rootRelayHint: "wss://fallback.example.com"
        )
        #expect(tags.contains(["e", Self.rootId, "wss://nos.lol", "root", Self.rootPubkey]))
        #expect(tags.contains(["e", Self.parentId, "wss://relay.primal.net", "reply", Self.parentPubkey]))
    }

    @Test func nip10_nestedReply_stripsPrivateUpstreamRootHint_andFallsBackToRootRelayHint() {
        let parent = Self.makeEvent(
            id: Self.parentId,
            pubkey: Self.parentPubkey,
            tags: [
                ["e", Self.rootId, "wss://pantry.zap.cooking", "root", Self.rootPubkey]
            ]
        )
        let tags = Nip10.buildReplyTags(
            replyTo: parent,
            relayHint: "wss://relay.primal.net",
            rootRelayHint: "wss://nos.lol"
        )
        #expect(tags.contains(["e", Self.rootId, "wss://nos.lol", "root", Self.rootPubkey]))
        #expect(tags.contains(["e", Self.parentId, "wss://relay.primal.net", "reply", Self.parentPubkey]))
        #expect(tags.contains(["p", Self.rootPubkey]))
        #expect(tags.contains(["p", Self.parentPubkey]))
    }

    @Test func nip10_nestedReply_omitsFifthSlotWhenRootAuthorUnknown_andUsesExplicitRootWhenKnown() {
        let parentWithoutRootAuthor = Self.makeEvent(
            id: Self.parentId,
            pubkey: Self.parentPubkey,
            tags: [["e", Self.rootId, "wss://nos.lol", "root"]]
        )
        let unknownRootTags = Nip10.buildReplyTags(
            replyTo: parentWithoutRootAuthor,
            relayHint: "wss://relay.primal.net"
        )
        #expect(unknownRootTags.contains(["e", Self.rootId, "wss://nos.lol", "root"]))
        #expect(unknownRootTags.contains(["e", Self.parentId, "wss://relay.primal.net", "reply", Self.parentPubkey]))

        let explicitRoot = Self.makeEvent(id: Self.rootId, pubkey: Self.rootPubkey)
        let knownRootTags = Nip10.buildReplyTags(
            replyTo: parentWithoutRootAuthor,
            relayHint: "wss://relay.primal.net",
            root: explicitRoot
        )
        #expect(knownRootTags.contains(["e", Self.rootId, "wss://nos.lol", "root", Self.rootPubkey]))
        #expect(knownRootTags.contains(["p", Self.rootPubkey]))
    }

    // MARK: - 4. ComposeViewModel NIP-10 & NIP-37 draft reload

    @Test @MainActor func composeBuildBaseTags_usesNip10WithHintsAndAuthorPubkeys() {
        let root = Self.makeEvent(id: Self.rootId, pubkey: Self.rootPubkey)
        let parent = Self.makeEvent(
            id: Self.parentId,
            pubkey: Self.parentPubkey,
            tags: [["e", Self.rootId, "wss://pantry.zap.cooking", "root"]]
        )
        let vm = ComposeViewModel(keypair: Self.keypair, mode: .reply(parent: parent, root: root))
        vm.content = "reply body"
        let tags = vm.buildBaseTags(
            kind: 1,
            materializedContent: vm.content,
            relayHints: .init(parentHint: "wss://relay.primal.net", rootHint: "wss://nos.lol")
        )
        #expect(tags.contains(["e", Self.rootId, "wss://nos.lol", "root", Self.rootPubkey]))
        #expect(tags.contains(["e", Self.parentId, "wss://relay.primal.net", "reply", Self.parentPubkey]))
        #expect(!tags.flatMap { $0 }.contains { $0.contains("pantry.zap.cooking") })
    }

    @Test @MainActor func composeLoadDraft_preservesValidRootHintAndAuthor_andStripsPrivateRelays() {
        let vm = ComposeViewModel(keypair: Self.keypair)
        let draft = Nip37.Draft(
            dTag: "draft-1",
            innerKind: 1,
            content: "wip reply",
            tags: [
                ["e", Self.rootId, "wss://nos.lol/", "root", Self.rootPubkey],
                ["e", Self.parentId, "wss://relay.primal.net/", "reply", Self.parentPubkey],
                ["p", Self.rootPubkey],
                ["p", Self.parentPubkey]
            ],
            createdAt: 1_700_000_000,
            wrapperEventId: "w1"
        )
        vm.loadDraft(draft)
        let rebuilt = vm.buildBaseTags(kind: vm.determineKind(), materializedContent: vm.content)
        #expect(rebuilt.contains(["e", Self.rootId, "wss://nos.lol", "root", Self.rootPubkey]))
        #expect(rebuilt.contains(["e", Self.parentId, "wss://relay.primal.net", "reply", Self.parentPubkey]))

        // Private relays in saved draft must be stripped; unknown root author must NOT
        // be filled with parentAuthor.
        let vm2 = ComposeViewModel(keypair: Self.keypair)
        let privateUnknownRootDraft = Nip37.Draft(
            dTag: "draft-2",
            innerKind: 1,
            content: "wip reply 2",
            tags: [
                ["e", Self.rootId, "wss://pantry.zap.cooking", "root"],
                ["e", Self.parentId, "wss://pantry.zap.cooking", "reply", Self.parentPubkey],
                ["p", Self.parentPubkey]
            ],
            createdAt: 1_700_000_000,
            wrapperEventId: "w2"
        )
        vm2.loadDraft(privateUnknownRootDraft)
        let rebuilt2 = vm2.buildBaseTags(kind: vm2.determineKind(), materializedContent: vm2.content)
        #expect(rebuilt2.contains(["e", Self.rootId, "", "root"]))
        #expect(rebuilt2.contains(["e", Self.parentId, "", "reply", Self.parentPubkey]))
        #expect(!rebuilt2.contains { $0.count >= 5 && $0[0] == "e" && $0[1] == Self.rootId })
    }

    @Test @MainActor func composeLoadDraft_preservesNip22CommentAndQuoteHints() {
        let vmComment = ComposeViewModel(keypair: Self.keypair)
        let commentDraft = Nip37.Draft(
            dTag: "draft-comment",
            innerKind: Nip22.kindComment,
            content: "wip comment",
            tags: [
                ["E", Self.rootId, "wss://nos.lol", Self.rootPubkey],
                ["K", "1"],
                ["P", Self.rootPubkey, "wss://nos.lol"],
                ["e", Self.parentId, "wss://relay.primal.net", Self.parentPubkey],
                ["k", "1111"],
                ["p", Self.parentPubkey, "wss://relay.primal.net"]
            ],
            createdAt: 1_700_000_000,
            wrapperEventId: "wc1"
        )
        vmComment.loadDraft(commentDraft)
        #expect(vmComment.determineKind() == Nip22.kindComment)
        let commentTags = vmComment.buildBaseTags(kind: vmComment.determineKind(), materializedContent: vmComment.content)
        #expect(commentTags.contains(["E", Self.rootId, "wss://nos.lol", Self.rootPubkey]))
        #expect(commentTags.contains(["e", Self.parentId, "wss://relay.primal.net", Self.parentPubkey]))

        let vmQuote = ComposeViewModel(keypair: Self.keypair)
        let quoteDraft = Nip37.Draft(
            dTag: "draft-quote",
            innerKind: 1,
            content: "my take",
            tags: [
                ["q", Self.parentId, "wss://relay.primal.net", Self.parentPubkey],
                ["p", Self.parentPubkey, "wss://relay.primal.net"]
            ],
            createdAt: 1_700_000_000,
            wrapperEventId: "wq1"
        )
        vmQuote.loadDraft(quoteDraft)
        let quoteTags = vmQuote.buildBaseTags(kind: 1, materializedContent: vmQuote.content)
        #expect(quoteTags.contains(["q", Self.parentId, "wss://relay.primal.net", Self.parentPubkey]))
        #expect(quoteTags.contains(["p", Self.parentPubkey, "wss://relay.primal.net"]))
    }

    // MARK: - 5. NIP-22 comments (kind 1111)

    @Test func nip22_sanitizesHints_preservesValidUpstreamRoot_andLeavesExternalIUntouched() {
        // Event-root comment with valid upstream root hint
        let eventComment = Self.makeEvent(
            id: Self.parentId,
            pubkey: Self.parentPubkey,
            kind: Nip22.kindComment,
            tags: [
                ["E", Self.rootId, "wss://nos.lol/", Self.rootPubkey],
                ["K", "1"],
                ["P", Self.rootPubkey, "wss://nos.lol/"]
            ]
        )
        let eventTags = Nip22.buildReplyTags(
            to: eventComment,
            relayHint: "wss://relay.primal.net/",
            rootRelayHint: "wss://other.example.com"
        )
        #expect(eventTags?.contains(["E", Self.rootId, "wss://nos.lol", Self.rootPubkey]) == true)
        #expect(eventTags?.contains(["P", Self.rootPubkey, "wss://nos.lol"]) == true)
        #expect(eventTags?.contains(["e", Self.parentId, "wss://relay.primal.net", Self.parentPubkey]) == true)
        #expect(eventTags?.contains(["p", Self.parentPubkey, "wss://relay.primal.net"]) == true)

        // Private upstream E hint is stripped and replaced with rootRelayHint
        let privateRootComment = Self.makeEvent(
            id: Self.parentId,
            pubkey: Self.parentPubkey,
            kind: Nip22.kindComment,
            tags: [
                ["E", Self.rootId, "wss://pantry.zap.cooking", Self.rootPubkey],
                ["K", "1"],
                ["P", Self.rootPubkey, "wss://pantry.zap.cooking"]
            ]
        )
        let cleanedTags = Nip22.buildReplyTags(
            to: privateRootComment,
            relayHint: "wss://pantry.zap.cooking",
            rootRelayHint: "wss://nos.lol"
        )
        #expect(cleanedTags?.contains(["E", Self.rootId, "wss://nos.lol", Self.rootPubkey]) == true)
        #expect(cleanedTags?.contains(["P", Self.rootPubkey, "wss://nos.lol"]) == true)
        #expect(cleanedTags?.contains(["e", Self.parentId, "", Self.parentPubkey]) == true)
        #expect(cleanedTags?.contains(["p", Self.parentPubkey]) == true)

        // External web URL `I` tag stays verbatim
        let url = "https://zap.cooking/recipe/tacos"
        let webComment = Self.makeEvent(
            id: Self.parentId,
            pubkey: Self.parentPubkey,
            kind: Nip22.kindComment,
            tags: [
                ["I", url],
                ["K", "web"]
            ]
        )
        let webTags = Nip22.buildReplyTags(
            to: webComment,
            relayHint: "wss://relay.primal.net",
            rootRelayHint: "wss://nos.lol"
        )
        #expect(webTags?.contains(["I", url]) == true)
        #expect(webTags?.contains(["K", "web"]) == true)
        #expect(webTags?.contains(["e", Self.parentId, "wss://relay.primal.net", Self.parentPubkey]) == true)
        #expect(webTags?.contains(["p", Self.parentPubkey, "wss://relay.primal.net"]) == true)
    }

    // MARK: - 6. NIP-25 reactions (kind 7)

    @Test func nip25_reactionTags_alwaysIncludesTargetPubkeyOnE_andSanitizesHints() {
        let target = Self.makeEvent(id: Self.parentId, pubkey: Self.parentPubkey, kind: 1)

        let noHint = Nip25.reactionTags(targetEvent: target, relayHint: nil)
        #expect(noHint.contains(["e", Self.parentId, "", Self.parentPubkey]))
        #expect(noHint.contains(["p", Self.parentPubkey]))

        let withHint = Nip25.reactionTags(targetEvent: target, relayHint: "wss://relay.primal.net/")
        #expect(withHint.contains(["e", Self.parentId, "wss://relay.primal.net", Self.parentPubkey]))
        #expect(withHint.contains(["p", Self.parentPubkey, "wss://relay.primal.net"]))

        let withPrivate = Nip25.reactionTags(targetEvent: target, relayHint: "wss://pantry.zap.cooking")
        #expect(withPrivate.contains(["e", Self.parentId, "", Self.parentPubkey]))
        #expect(withPrivate.contains(["p", Self.parentPubkey]))
    }

    // MARK: - 7. NIP-18 quotes & reposts

    @Test func nip18_buildQuoteAndRepostTags_includePubkeyAndValidatedHints() {
        let recipe = Self.makeEvent(
            id: Self.parentId,
            pubkey: Self.parentPubkey,
            kind: 30023,
            tags: [["d", "spicy-ramen"]]
        )
        let coord = "30023:\(Self.parentPubkey):spicy-ramen"

        let quoteWithHint = Nip18.buildQuoteTags(event: recipe, relayHint: "wss://relay.primal.net/")
        #expect(quoteWithHint.contains(["q", Self.parentId, "wss://relay.primal.net", Self.parentPubkey]))
        #expect(quoteWithHint.contains(["p", Self.parentPubkey, "wss://relay.primal.net"]))
        #expect(quoteWithHint.contains(["a", coord, "wss://relay.primal.net"]))

        let quotePrivate = Nip18.buildQuoteTags(event: recipe, relayHint: "wss://pantry.zap.cooking")
        #expect(quotePrivate.contains(["q", Self.parentId, "", Self.parentPubkey]))
        #expect(quotePrivate.contains(["p", Self.parentPubkey]))
        #expect(quotePrivate.contains(["a", coord]))

        let repostWithHint = Nip18.buildRepostTags(
            event: recipe,
            relayHint: "wss://nos.lol/",
            includeClientTag: false
        )
        #expect(repostWithHint.contains(["e", Self.parentId, "wss://nos.lol"]))
        #expect(repostWithHint.contains(["p", Self.parentPubkey, "wss://nos.lol"]))
        #expect(repostWithHint.contains(["a", coord, "wss://nos.lol"]))

        let repostPrivate = Nip18.buildRepostTags(
            event: recipe,
            relayHint: "wss://pantry.zap.cooking",
            includeClientTag: false
        )
        #expect(repostPrivate.contains(["e", Self.parentId, ""]))
        #expect(repostPrivate.contains(["p", Self.parentPubkey]))
        #expect(repostPrivate.contains(["a", coord]))
    }

    @Test func nip18_appendQuoteUri_stripsPrivateRelayHints() {
        let note = Self.makeEvent(id: Self.parentId, pubkey: Self.parentPubkey, kind: 1)
        let body = Nip18.appendQuoteUri(
            content: "check this out",
            quoting: note,
            relayHints: ["wss://pantry.zap.cooking", "wss://relay.primal.net/"]
        )
        guard let range = body.range(of: "nostr:nevent1") else {
            Issue.record("Expected nevent URI in \(body)"); return
        }
        let bech = String(body[range.lowerBound...].dropFirst("nostr:".count))
        guard case .noteRef(let decodedId, let relays, let author)? = try? Nip19.neventDecode(bech) else {
            Issue.record("Failed to decode nevent \(bech)"); return
        }
        #expect(decodedId == Self.parentId)
        #expect(author == Self.parentPubkey)
        #expect(relays == ["wss://relay.primal.net"])
    }

    // MARK: - 8. NIP-53 live chat & chat reactions

    @Test func nip53_chatMessageAndReactionTags_validateHintsAndIncludeAuthorPubkeys() {
        let coord = "30311:\(Self.rootPubkey):cooking-live"

        let msgTags = Nip53.buildChatMessageTags(
            aTagValue: coord,
            hostPubkey: Self.rootPubkey,
            streamRelayHint: "wss://relay.primal.net/",
            replyTo: (id: Self.parentId, pubkey: Self.parentPubkey),
            includeClientTag: false
        )
        #expect(msgTags.contains(["a", coord, "wss://relay.primal.net"]))
        #expect(msgTags.contains(["p", Self.rootPubkey, "wss://relay.primal.net"]))
        #expect(msgTags.contains(["e", Self.parentId, "wss://relay.primal.net", "reply", Self.parentPubkey]))
        #expect(msgTags.contains(["p", Self.parentPubkey, "wss://relay.primal.net"]))

        // Private stream relay is stripped on both chat message and chat reaction
        let privateMsgTags = Nip53.buildChatMessageTags(
            aTagValue: coord,
            hostPubkey: Self.rootPubkey,
            streamRelayHint: "wss://pantry.zap.cooking",
            replyTo: (id: Self.parentId, pubkey: Self.parentPubkey),
            includeClientTag: false
        )
        #expect(privateMsgTags.contains(["a", coord, ""]))
        #expect(privateMsgTags.contains(["p", Self.rootPubkey]))
        #expect(privateMsgTags.contains(["e", Self.parentId, "", "reply", Self.parentPubkey]))
        #expect(privateMsgTags.contains(["p", Self.parentPubkey]))

        let rxTags = Nip53.buildChatReactionTags(
            aTagValue: coord,
            messageId: Self.parentId,
            targetPubkey: Self.parentPubkey,
            streamRelayHint: "wss://nos.lol/",
            includeClientTag: false
        )
        #expect(rxTags.contains(["e", Self.parentId, "wss://nos.lol", Self.parentPubkey]))
        #expect(rxTags.contains(["p", Self.parentPubkey, "wss://nos.lol"]))
        #expect(rxTags.contains(["a", coord, "wss://nos.lol"]))
        #expect(rxTags.contains(["k", "1311"]))

        let privateRxTags = Nip53.buildChatReactionTags(
            aTagValue: coord,
            messageId: Self.parentId,
            targetPubkey: Self.parentPubkey,
            streamRelayHint: "wss://pantry.zap.cooking",
            includeClientTag: false
        )
        #expect(privateRxTags.contains(["e", Self.parentId, "", Self.parentPubkey]))
        #expect(privateRxTags.contains(["p", Self.parentPubkey]))
        #expect(privateRxTags.contains(["a", coord]))
    }

    @Test func nip53_liveActivityParse_filtersPrivateAndInvalidRelayHints() {
        let streamEvent = Self.makeEvent(
            id: Self.rootId,
            pubkey: Self.rootPubkey,
            kind: Nip53.kindLiveActivity,
            tags: [
                ["d", "cooking-live"],
                ["title", "Pasta Night"],
                ["status", "live"],
                ["relay", "wss://pantry.zap.cooking"],
                ["r", "http://bad.example"],
                ["relay", "wss://relay.primal.net/"],
                ["r", "wss://nos.lol"]
            ]
        )
        let activity = Nip53.parseLiveActivity(streamEvent)
        #expect(activity?.relayHints == ["wss://relay.primal.net", "wss://nos.lol"])
    }

    // MARK: - 9. RecipeShare naddr hint sanitization

    @Test @MainActor func recipeShare_naddr_filtersPrivateRelays() {
        let recipe = Self.makeEvent(
            id: Self.parentId,
            pubkey: Self.parentPubkey,
            kind: 30023,
            tags: [["d", "garlic-pasta"]]
        )
        guard let naddr = RecipeShare.naddr(
            for: recipe,
            relays: ["wss://pantry.zap.cooking", "http://bad.example", "wss://relay.primal.net/", "wss://nos.lol"]
        ) else {
            Issue.record("Expected naddr"); return
        }
        guard case .addressRef(_, let relays, _, _)? = try? Nip19.naddrDecode(naddr) else {
            Issue.record("Failed to decode naddr"); return
        }
        #expect(relays == ["wss://relay.primal.net", "wss://nos.lol"])
    }

    // MARK: - 10. Outbox publish routing alignment

    @Test func relayRouting_participantPubkeys_extractsUniqueValidHexExcludingSelf() {
        let tags: [[String]] = [
            ["p", Self.selfPubkey],
            ["p", Self.parentPubkey, "wss://nos.lol"],
            ["P", Self.rootPubkey, "wss://relay.primal.net"],
            ["p", Self.parentPubkey],
            ["p", "not-a-hex-pubkey"],
            ["e", Self.otherPubkey]
        ]
        let participants = RelayRouting.participantPubkeys(
            fromTags: tags,
            extraPubkeys: [Self.otherPubkey],
            excluding: Self.selfPubkey
        )
        #expect(participants == [Self.otherPubkey, Self.parentPubkey, Self.rootPubkey])
    }

    @Test func relayRouting_composePublishRelays_combinesOwnWritesAndParticipantReads() {
        let relays = RelayRouting.composePublishRelays(
            ownWriteRelays: ["wss://own-write.example.com/"],
            fallbackWriteRelays: ["wss://fallback.example.com"],
            participantReadRelays: [
                ["wss://alice-inbox.example.com", "wss://own-write.example.com"],
                ["wss://bob-inbox.example.com", "http://bad.example.com"]
            ]
        )
        #expect(relays == [
            "wss://own-write.example.com",
            "wss://alice-inbox.example.com",
            "wss://bob-inbox.example.com"
        ])

        // Empty own write list falls back to fallbackWriteRelays while still fanning out to participants.
        let withFallback = RelayRouting.composePublishRelays(
            ownWriteRelays: [],
            fallbackWriteRelays: ["wss://fallback.example.com"],
            participantReadRelays: [["wss://alice-inbox.example.com"]]
        )
        #expect(withFallback == [
            "wss://fallback.example.com",
            "wss://alice-inbox.example.com"
        ])
    }

    @Test func relayRouting_interactionPublishRelays_includesSenderOwnWriteRelays() {
        let withOwn = RelayRouting.interactionPublishRelays(
            ownWriteRelays: ["wss://sender-write.example.com/"],
            targetReadRelays: ["wss://target-read.example.com"],
            scoreboardRelays: ["wss://scoreboard.example.com"]
        )
        #expect(withOwn == [
            "wss://target-read.example.com",
            "wss://sender-write.example.com"
        ])

        let withoutOwn = RelayRouting.interactionPublishRelays(
            ownWriteRelays: [],
            targetReadRelays: ["wss://target-read.example.com"],
            scoreboardRelays: ["wss://scoreboard.example.com"]
        )
        #expect(withoutOwn == [
            "wss://target-read.example.com",
            "wss://scoreboard.example.com"
        ])
    }
}
