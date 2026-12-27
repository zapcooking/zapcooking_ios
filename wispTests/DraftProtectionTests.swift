import Foundation
import Testing
@testable import wisp

/// Saving a reopened draft replaces it under the same `d` tag, so the composer
/// may only open what it can save back as the same thing. No relay is touched.
@MainActor
struct DraftProtectionTests {

    private func account() throws -> Keypair {
        let priv = Schnorr.randomPrivkey()
        return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
    }

    private func draft(_ kind: Int, _ content: String = "words", tags: [[String]] = [], at: Int = 1_700_000_000) -> Nip37.Draft {
        Nip37.Draft(dTag: "d-\(kind)", innerKind: kind, content: content, tags: tags, createdAt: at, wrapperEventId: "w")
    }

    private func wrapper(k: String?) -> NostrEvent {
        NostrEvent(id: "w", pubkey: "me", kind: 31234, createdAt: 5,
                   tags: [["d", "x"]] + (k.map { [["k", $0]] } ?? []), content: "", sig: "")
    }

    private static let id = String(repeating: "a", count: 64)
    private static let author = String(repeating: "b", count: 64)

    // MARK: - Which kind a draft is

    @Test func kind_isTheInnerOne_thenTheWrappers_thenANote() throws {
        func kind(_ json: String, k: String?) -> Int? { Nip37.parseDraft(wrapper: wrapper(k: k), decryptedJSON: json)?.innerKind }
        #expect(kind(#"{"kind":1,"content":"a"}"#, k: "30023") == 1)
        #expect(kind(#"{"content":"a"}"#, k: "30023") == 30023)
        #expect(kind(#"{"content":"a"}"#, k: nil) == 1)
        #expect(kind(#"{"content":"a"}"#, k: "junk") == 1)
    }

    // MARK: - What opens

    @Test func articlesRecipesAndUnknownKinds_doNotOpen_andLeaveTheComposerAlone() throws {
        for kind in [30023, 30024, 9802, 34235] {
            let saved = draft(kind, "# Body", tags: [["title", "Peposo"], ["image", "https://x.test/a.jpg"]])
            #expect(!ComposeViewModel.canReopen(saved))
            let vm = ComposeViewModel(keypair: try account())
            vm.loadDraft(saved)
            #expect(vm.currentDraftId == nil, "kind \(kind) would be saved over")
            #expect(vm.content.isEmpty)
        }
    }

    @Test func comments_openOnlyWhenTheyAnswerAComment() {
        let root = [["E", Self.id, "", Self.author], ["K", "1"], ["P", Self.author]]
        let toComment = root + [["e", Self.author, "", Self.id], ["k", "1111"], ["p", Self.id]]
        let toNote = root + [["e", Self.id, "", Self.author], ["k", "1"], ["p", Self.author]]
        let toPage = [["I", "https://x.test"], ["K", "web"], ["i", "https://x.test"], ["k", "web"]]
        #expect(ComposeViewModel.canReopen(draft(1111, tags: toComment), recipeComments: false))
        #expect(!ComposeViewModel.canReopen(draft(1111, tags: toNote), recipeComments: false))
        #expect(!ComposeViewModel.canReopen(draft(1111, tags: toPage), recipeComments: false))
        #expect(!ComposeViewModel.canReopen(draft(1111), recipeComments: false))
    }

    @Test func aRecipeComment_opensOnlyWhileRecipeCommentsAreOn() {
        let address = "30023:\(Self.author):pasta"
        let tags = [["A", address], ["K", "30023"], ["P", Self.author], ["a", address], ["k", "30023"],
                    ["p", Self.author], ["e", Self.id, "", Self.author]]
        #expect(ComposeViewModel.canReopen(draft(1111, tags: tags), recipeComments: true))
        #expect(!ComposeViewModel.canReopen(draft(1111, tags: tags), recipeComments: false))
    }

    @Test func galleryPosts_openUnlessTheyWouldChange() {
        let photo = ["imeta", "url https://x.test/a.jpg", "m image/jpeg"]
        let tall = ["imeta", "url https://x.test/a.mp4", "m video/mp4", "dim 720x1280"]
        #expect(ComposeViewModel.canReopen(draft(20, tags: [photo])))
        #expect(ComposeViewModel.canReopen(draft(20)))
        #expect(ComposeViewModel.canReopen(draft(22, tags: [tall])))
        // A title the composer has no field for, and media that says another kind.
        #expect(!ComposeViewModel.canReopen(draft(20, tags: [["title", "Dinner"], photo])))
        #expect(!ComposeViewModel.canReopen(draft(21, tags: [tall])))
        #expect(!ComposeViewModel.canReopen(draft(22, tags: [photo])))
    }

    /// Everything that opens is saved back as the kind it was.
    @Test func whatOpens_keepsItsKind() throws {
        let photo = ["imeta", "url https://x.test/a.jpg", "m image/jpeg"]
        let video = ["imeta", "url https://x.test/a.mp4", "m video/mp4", "dim 1280x720"]
        let comment = [["E", Self.id], ["K", "1"], ["e", Self.author, "", Self.id], ["k", "1111"], ["p", Self.id]]
        let option = [["option", "a", "Yes"], ["option", "b", "No"]]
        let zap = [["poll_option", "0", "Yes"], ["poll_option", "1", "No"]]
        for saved in [draft(1), draft(1, tags: [["e", Self.id, "", "reply"]]), draft(1111, tags: comment), draft(20, tags: [photo]),
                      draft(21, tags: [video]), draft(1068, tags: option), draft(6969, tags: zap)] {
            let vm = ComposeViewModel(keypair: try account())
            vm.loadDraft(saved)
            #expect(vm.currentDraftId == saved.dTag)
            #expect(vm.determineKind() == saved.innerKind)
        }
    }

    @Test func theContentWarning_survives() throws {
        let vm = ComposeViewModel(keypair: try account())
        vm.loadDraft(draft(1, tags: [["content-warning", ""]]))
        #expect(vm.explicit)
        #expect(vm.buildBaseTags(kind: 1, materializedContent: vm.content).contains(["content-warning", ""]))
    }

    // MARK: - Polls

    @Test func aPoll_comesBackWithItsOptionsTypeAndClosingTime() throws {
        let end = NostrClock.now() + 50_000
        let vm = ComposeViewModel(keypair: try account())
        vm.loadDraft(draft(1068, "Brisket or ribs?", tags: Nip88.buildPollTags(
            options: [.init(id: "a", label: "Brisket"), .init(id: "b", label: "Ribs"), .init(id: "c", label: "Both")],
            pollType: .multiplechoice, endsAt: end
        )))
        #expect(vm.content == "Brisket or ribs?")
        #expect(vm.pollOptions == ["Brisket", "Ribs", "Both"])
        #expect(vm.pollDurationIsCustom)
        let tags = vm.buildBaseTags(kind: vm.determineKind(), materializedContent: vm.content)
        #expect(tags.filter { $0[0] == "option" }.map { $0[2] } == ["Brisket", "Ribs", "Both"])
        #expect(tags.contains(["polltype", "multiplechoice"]))
        #expect(tags.contains(["endsAt", String(end)]))
    }

    @Test func aZapPoll_comesBackWithItsLimits() throws {
        let end = NostrClock.now() + 50_000
        let saved = Nip69.buildZapPollTags(
            options: [.init(index: 0, label: "Yes"), .init(index: 1, label: "No")], valueMinimum: 21, valueMaximum: 2100, closedAt: end
        )
        let vm = ComposeViewModel(keypair: try account())
        vm.loadDraft(draft(6969, "Zap it?", tags: saved))
        let tags = vm.buildBaseTags(kind: vm.determineKind(), materializedContent: vm.content)
        for tag in saved { #expect(tags.contains(tag)) }
        // The composer can't write this one back.
        #expect(!ComposeViewModel.canReopen(draft(6969, tags: saved + [["consensus_threshold", "50"]])))
    }

    @Test func aPollWithoutAnEnd_staysOpen_andOneAlreadyOver_getsADay() throws {
        let options = [["option", "a", "Yes"]]
        let open = ComposeViewModel(keypair: try account())
        open.loadDraft(draft(1068, tags: options))
        #expect(open.pollEndsAt == nil && open.pollLength == nil && !open.pollDurationIsCustom)
        #expect(open.pollOptions == ["Yes", ""])

        let over = ComposeViewModel(keypair: try account())
        over.loadDraft(draft(1068, tags: options + [["endsAt", "1700000100"]]))
        #expect(over.pollDurationPreset == .oneDay)
        #expect(try #require(over.pollEndsAt) > NostrClock.now() + 86_000)
    }

    // MARK: - The Drafts list

    @Test func anArticleRow_hasATitleAndAPlainExcerpt() {
        let body = "## Chef's notes\n\n![pot](https://x.test/p.jpg) A **slow** stew from [Impruneta](https://x.test).\n- pepper"
        let recipe = draft(30023, body, tags: [["title", "Peposo"], ["t", "zapcooking"]])
        #expect(recipe.isLongForm && recipe.isRecipe)
        #expect(DraftExcerpt.text(for: recipe) == "Chef's notes A slow stew from Impruneta. pepper")
        let article = draft(30024, body, tags: [["title", " "], ["summary", "Short."], ["t", "food"]])
        #expect(article.isLongForm && !article.isRecipe)
        #expect(article.tagValue("title") == nil)
        #expect(DraftExcerpt.text(for: article) == "Short.")
        #expect(DraftExcerpt.text(for: draft(30023, String(repeating: "a", count: 300))).count == 201)
        #expect(!draft(1, tags: [["t", "zapcooking"]]).isRecipe)
    }

    /// Read from a relay that answers from memory: the kind outside is used, a
    /// title alone is worth showing, and the app's own old deletes stay hidden.
    @Test func theList_showsATitleOnlyArticle_andHidesDeletedDrafts() async throws {
        let me = try account()
        func saved(_ d: String, k: Int, _ json: String) async throws -> NostrEvent {
            let cipher = try await Signer.nip44Encrypt(keypair: me, peerPubkey: me.pubkey, plaintext: json)
            return try await Signer.sign(keypair: me, kind: 31234, tags: [["d", d], ["k", String(k)]], content: cipher, createdAt: 10)
        }
        let events = [
            try await saved("article", k: 30023, #"{"content":"","tags":[["title","Only a title"]]}"#),
            try await saved("gone", k: 1, #"{"kind":1,"content":"","tags":[]}"#),
        ]
        let vm = DraftsViewModel(keypair: me)
        vm.draftRelays.homes = { _ in ["wss://a.test"] }
        vm.draftRelays.query = { _, _ in events }
        await vm.loadDrafts()
        #expect(vm.drafts.map(\.dTag) == ["article"])
        #expect(vm.drafts.first?.innerKind == 30023)
    }
}
