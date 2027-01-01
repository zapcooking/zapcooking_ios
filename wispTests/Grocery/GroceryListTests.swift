import Foundation
import Testing
@testable import wisp

/// The saved format: web `docs/grocery-contract.md` on the shared vectors, then what
/// those don't cover. Signing and encryption are real, with throwaway keys.
@MainActor
@Suite(.serialized)
struct GroceryListTests {

    private let listId = "m3abc-x1y2z3"

    private func account() throws -> Keypair {
        let priv = Schnorr.randomPrivkey()
        return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
    }

    private func vectors() throws -> MealPlanJSON { try MealPlanFixtures.load("grocery-list.vectors") }

    /// Every case Android runs.
    private func cases(_ section: String, count: Int) throws -> [MealPlanJSON] {
        let cases = try #require(vectors()[section]).items.filter {
            $0["clients"]?.items.contains(.string("android")) ?? true
        }
        #expect(cases.count == count)
        return cases
    }

    private func label(_ c: MealPlanJSON) -> Comment { "\(c["name"]?.stringValue ?? "?")" }

    private func tags(_ c: MealPlanJSON) -> [[String]] {
        c["tags"]?.items.map { $0.items.compactMap(\.stringValue) } ?? []
    }

    private func signed(_ plaintext: String, tags: [[String]], by me: Keypair, at date: Int = 1_700_000_123) async throws -> NostrEvent {
        let content = try await Signer.nip44Encrypt(keypair: me, peerPubkey: me.pubkey, plaintext: plaintext)
        return try await Signer.sign(keypair: me, kind: 30078, tags: tags, content: content, createdAt: date)
    }

    private func open(_ event: NostrEvent, _ me: Keypair) async throws -> GroceryList {
        guard case .open(let list) = try await GroceryEvents.read(event, keypair: me) else {
            Issue.record("expected an open list")
            throw CancellationError()
        }
        return list
    }

    private func open(_ c: MealPlanJSON, _ me: Keypair) async throws -> GroceryList {
        let date = try #require(vectors()["created_at"]?.secondsValue)
        return try await open(signed(#require(c["content"]).serialized(), tags: tags(c), by: me, at: date), me)
    }

    private func parse(_ text: String) -> GroceryList? {
        GroceryList.parse(text, id: listId, tags: [], eventDate: 100)
    }

    /// Saved with a clock that's behind, so the date rule has to do the work.
    private func save(_ list: GroceryList, _ me: Keypair) async throws -> (event: NostrEvent, content: MealPlanJSON.Object) {
        let event = try await GroceryEvents.make(list.stampedForPublish(now: 1), keypair: me)
        let text = try await Signer.nip44Decrypt(keypair: me, peerPubkey: me.pubkey, payload: event.content)
        return (event, try #require(MealPlanJSON.parse(text).objectValue))
    }

    private func without(_ json: MealPlanJSON?, _ keys: String...) -> MealPlanJSON.Object? {
        json?.objectValue?.filter { !keys.contains($0.key) }
    }

    private func apply(_ steps: MealPlanJSON?, to list: GroceryList) throws -> GroceryList {
        try #require(steps).items.reduce(list) { list, step in
            let id = step["id"]?.stringValue ?? ""
            switch step["op"]?.stringValue {
            case "rename": return GroceryMutations.rename(list, to: step["title"]?.stringValue ?? "")
            case "check": return GroceryMutations.setChecked(id, in: list, to: step["checked"] == .bool(true))
            case "delete": return GroceryMutations.remove([id], from: list)
            case "add":
                let raw = try #require(step["item"])
                return GroceryMutations.add([try #require(GroceryItem(json: raw))], to: list)
            case "edit":
                let old = try #require(list.items.first { $0.id == id })
                return GroceryMutations.edit(
                    id, in: list, name: step["name"]?.stringValue ?? old.name,
                    quantity: step["quantity"]?.stringValue ?? old.quantity,
                    category: step["category"]?.stringValue ?? old.category
                )
            default:
                Issue.record("unknown step")
                return list
            }
        }
    }

    // MARK: - F1, F2: shared vectors

    @Test func linksAreReadFromTheRightPlace() async throws {
        let me = try account()
        for c in try cases("read", count: 13) {
            let list = try await open(c, me)
            #expect(MealPlanJSON.array(list.recipeLinks.map(MealPlanJSON.string)) == c["expectedLinks"], label(c))
            // Saving it back unchanged loses nothing either.
            let saved = try await save(list, me).content
            #expect(without(.object(saved), "updatedAt", "recipeLinks") == without(c["content"], "updatedAt", "recipeLinks"), label(c))
            #expect(saved["recipeLinks"] == c["expectedLinks"], label(c))
        }
    }

    @Test func savesKeepEverythingTheCookDidNotChange() async throws {
        let me = try account()
        for c in try cases("save", count: 12) {
            let before = try await open(c, me)
            let (event, content) = try await save(apply(c["steps"], to: before), me)
            #expect(without(.object(content), "updatedAt") == without(c["expectedContent"], "updatedAt"), label(c))
            #expect(event.tags == [["d", "grocery-\(listId)"], ["client", "Zap Cooking"]], label(c))
            #expect(event.createdAt > before.updatedAt)
            #expect(content["updatedAt"]?.secondsValue == event.createdAt)
            #expect(Nip44.isV2Ciphertext(event.content) && event.hasValidSignature())
        }
    }

    @Test func release2WritesTheSameTags() async throws {
        let me = try account()
        for c in try cases("release2", count: 1) {
            let event = try await save(apply(c["steps"], to: open(c, me)), me).event
            #expect(MealPlanJSON.array(event.tags.map { .array($0.map(MealPlanJSON.string)) }) == c["expectedTags"])
        }
    }

    // MARK: - F3 to F7

    /// Compared as text: Swift's JSON reader can't tell some of these apart.
    @Test func unknownFieldsKeepTheirValueAndType() throws {
        let extras = #""x":{"big":9007199254740993,"deep":[1,true,null,{"a":0.1}],"flag":true,"none":null,"one":1}"#
        let list = try #require(parse(#"{"items":[{"id":"1","name":"a","sources":[{"recipeId":"r",\#(extras)}],\#(extras)},{"id":"2","name":"b"}],\#(extras)}"#))
        let saved = try GroceryMutations.setChecked("2", in: list, to: true).serialized()
        #expect(saved.components(separatedBy: extras).count == 4)
    }

    @Test func anUnreadableItemIsCountedAndKept() throws {
        let odd = ["7", "null", #""milk""#, #"{"id":"3","name":5}"#, #"{"checked":"yes","id":"3","name":"c"}"#,
                   #"{"addedAt":"now","id":"3","name":"c"}"#, #"{"name":"no id"}"#, #"{"id":"3","name":" "}"#]
        for raw in odd {
            let list = try #require(parse(#"{"items":[{"id":"1","name":"a"},\#(raw),{"id":"2","name":"b","checked":true}]}"#))
            #expect(list.items.map(\.id) == ["1", "2"] && list.unreadableItemCount == 1, "\(raw)")
            let edited = GroceryMutations.remove(["2", "3"], from: GroceryMutations.setChecked("1", in: list, to: true))
            #expect(edited.rawItems.count == 2, "\(raw)")
            #expect(try edited.rawItems.last?.serialized() == raw, "\(raw)")
        }
    }

    @Test func missingItemsAreNoneButOddOnesLockTheList() throws {
        #expect(parse("{}")?.items.isEmpty == true)
        for text in [#"{"items":"milk"}"#, #"{"items":{}}"#, #"{"items":null}"#, "[]", "null", "", "{", "7"] {
            #expect(parse(text) == nil, "\(text)")
        }
    }

    @Test func theAddressWinsOverTheIdInTheContent() async throws {
        let me = try account()
        let event = try await signed(#"{"id":"other","title":"T","items":[]}"#, tags: [["d", "grocery-real"]], by: me)
        let list = try await open(event, me)
        #expect(list.id == "real")
        let saved = try await save(list, me)
        #expect(saved.event.tags.first == ["d", "grocery-real"])
        #expect(saved.content["id"] == .string("real"))
    }

    @Test func anOldEncryptionListOpensWithALocalKeyAndSavesWithTheNewOne() async throws {
        let me = try account()
        let event = try await oldEvent(me)
        let list = try await open(event, me)
        #expect(list.title == "Old")
        #expect(Nip44.isV2Ciphertext(try await save(list, me).event.content))
    }

    @Test func anOldEncryptionListIsLockedForARemoteSignerWithoutAskingIt() async throws {
        let me = try account()
        let old = try await oldEvent(me)
        let new = try await signed(#"{"items":[]}"#, tags: [["d", "grocery-x"]], by: me)
        let signer = RefusingSigner()
        let key = "nip46_account_pubkeys", defaults = UserDefaults.standard
        defaults.set((defaults.stringArray(forKey: key) ?? []) + [me.pubkey], forKey: key)
        Signer.remoteSigningOverrides[me.pubkey] = signer
        defer {
            Signer.remoteSigningOverrides[me.pubkey] = nil
            let rest = (defaults.stringArray(forKey: key) ?? []).filter { $0 != me.pubkey }
            if rest.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(rest, forKey: key) }
        }
        let remote = Keypair(privkey: "", pubkey: me.pubkey)
        guard case .notUnlocked = try await GroceryEvents.read(old, keypair: remote) else {
            Issue.record("expected a locked list")
            return
        }
        #expect(await signer.requests == 0)
        guard case .notUnlocked = try await GroceryEvents.read(new, keypair: remote) else {
            Issue.record("expected a locked list")
            return
        }
        #expect(await signer.requests == 1)
    }

    private func oldEvent(_ me: Keypair) async throws -> NostrEvent {
        let secret = try Nip04.sharedSecret(privkey32: #require(Hex.decode(me.privkey)),
                                            peerXonlyPubkey32: #require(Hex.decode(me.pubkey)))
        let content = try Nip04.encrypt(#"{"title":"Old","items":[]}"#, sharedSecret: secret)
        return try await Signer.sign(keypair: me, kind: 30078, tags: [["d", "grocery-x"]], content: content, createdAt: 5)
    }

    // MARK: - Events

    @Test func onlyThisAccountsReadableListsOpen() async throws {
        let me = try account(), other = try account()
        let theirs = try await signed(#"{"items":[]}"#, tags: [["d", "grocery-x"]], by: other)
        #expect(try await GroceryEvents.read(theirs, keypair: me) == .notReadable)
        let junk = try await signed("not a list", tags: [["d", "grocery-x"]], by: me)
        #expect(try await GroceryEvents.read(junk, keypair: me) == .notReadable)
        for dTag in ["mealplan-2026-W29", "grocery-", "xgrocery-a"] {
            let event = try await signed("{}", tags: [["d", dTag], ["client", "Zap Cooking"]], by: me)
            #expect(GroceryEvents.listId(of: event) == nil, "\(dTag)")
        }
    }

    @Test func aDeletionNamesTheListAndItsEvent() async throws {
        let me = try account()
        let event = try await GroceryEvents.makeDeletion(listId: "x", eventId: "e1", createdAt: 9, keypair: me)
        #expect(event.kind == 5 && event.createdAt == 9 && event.content == "Deleted grocery list")
        #expect(event.tags == [["a", "30078:\(me.pubkey):grocery-x"], ["k", "30078"], ["e", "e1"]])
    }

    /// Web dates the content before signing, so either date can be the later one.
    @Test func aSaveIsDatedAfterBothDatesItReplaces() throws {
        for (content, event) in [(50, 60), (60, 50), (60, 60)] {
            let list = try #require(GroceryList.parse(#"{"updatedAt":\#(content)}"#, id: "x", tags: [], eventDate: event))
            #expect(list.stampedForPublish(now: 1).updatedAt == 61)
            #expect(list.stampedForPublish(now: 99).updatedAt == 99)
            #expect(list.createdAt == event)
        }
        #expect(try #require(parse(#"{"updatedAt":1e300}"#)).stampedForPublish(now: 1).updatedAt == .max)
    }

    @Test func aNewListHoldsEverythingAndReadsBackTheSame() throws {
        let item = GroceryItem(name: "milk", quantity: "1 l", category: "dairy", recipeId: "30023:p:a:b", addedAt: 3)
        let list = GroceryList(title: " ", recipeLinks: ["30023:p:a:b", "30023:p:a:b", "35000:p:x"], items: [item], now: 5)
        #expect(list.title == "New List" && list.items == [item])
        #expect(list.recipeLinks == ["30023:p:a:b"])
        #expect(list.createdAt == 5 && list.updatedAt == 5)
        #expect(try GroceryList.parse(list.serialized(), id: list.id, tags: [], eventDate: 5) == list)
        #expect(list.id.wholeMatch(of: /[0-9a-z]+-[0-9a-z]{6}/) != nil)
        #expect(GroceryList.newId() != GroceryList.newId())
    }

    // MARK: - Edits

    @Test func blankTitlesAndNamesAreIgnoredAndBlankNotesClear() throws {
        let list = try #require(parse(#"{"title":"T","notes":"n","items":[{"id":"1","name":"a"}]}"#))
        #expect(GroceryMutations.rename(list, to: " \n") == list)
        #expect(GroceryMutations.edit("1", in: list, name: " ", quantity: "", category: "other") == list)
        #expect(GroceryMutations.setNotes(list, to: " ").json["notes"] == nil)
        #expect(GroceryMutations.setNotes(list, to: "m").notes == "m")
        #expect(GroceryMutations.setChecked("2", in: list, to: true) == list)
        #expect(parse(#"{"title":" "}"#)?.title == "Untitled List")
    }

    @Test func aLinkIsAddedOnce() {
        let list = GroceryList(title: "T", recipeLinks: ["30023:p:a"])
        let more = GroceryMutations.addRecipeLink("30023:p:b", to: GroceryMutations.addRecipeLink("30023:p:a", to: list))
        #expect(more.recipeLinks == ["30023:p:a", "30023:p:b"])
    }

    /// `é` written two ways is two ids, as on web.
    @Test func idsAndLinksAreComparedByTheirBytes() {
        let list = GroceryList(
            title: "T", recipeLinks: ["30023:p:\u{E9}", "30023:p:e\u{301}"],
            items: [GroceryItem(id: "\u{E9}", name: "a", addedAt: 1), GroceryItem(id: "e\u{301}", name: "b", addedAt: 1)]
        )
        #expect(list.recipeLinks.count == 2)
        #expect(GroceryMutations.setChecked("e\u{301}", in: list, to: true).items.map(\.checked) == [false, true])
        #expect(GroceryMutations.remove(["\u{E9}"], from: list).items.map(\.name) == ["b"])
    }
}

private actor RefusingSigner: RemoteSigning {
    private(set) var requests = 0

    private func refuse() -> Signer.SignerError {
        requests += 1
        return .remoteSignerUnsupported
    }

    func signEvent(unsigned: [String: Any]) async throws -> NostrEvent { throw refuse() }
    func nip44Encrypt(peerPubkeyHex: String, plaintext: String) async throws -> String { throw refuse() }
    func nip44Decrypt(peerPubkeyHex: String, ciphertext: String) async throws -> String { throw refuse() }
}
