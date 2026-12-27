import Foundation
import Testing
@testable import wisp

/// Drafts made on the website open here and are saved back with nothing lost.
/// `web-note-drafts.json` was written by the website's own code.
@MainActor
struct DraftFormatTests {

    private static let quotedId = String(repeating: "c", count: 64)
    private static let quotedAuthor = String(repeating: "b", count: 64)
    private static let quoteLink = "nostr:nevent1qgsthwamhwamhwamhwamhwamhwamhwamhwamhwamhwamhwamhwamhwcpp4mhxue69uhkummn9ekx7mqqyrxvenxvenxvenxvenxvenxvenxvenxvenxvenxvenxvenxvenxvcf4fgz9"

    private struct Note: Decodable { let kind: Int; let tags: [[String]]; let content: String }

    private static func webDrafts() throws -> [String: Note] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("Resources/drafts/web-note-drafts.json")
        return try JSONDecoder().decode([String: Note].self, from: Data(contentsOf: file))
    }

    private func draft(_ kind: Int, _ content: String, _ tags: [[String]]) -> Nip37.Draft {
        Nip37.Draft(dTag: "d", innerKind: kind, content: content, tags: tags, createdAt: 1_700_000_000, wrapperEventId: "w")
    }

    private func web(_ name: String) throws -> Nip37.Draft {
        let note = try #require(try Self.webDrafts()[name])
        return draft(note.kind, note.content, note.tags)
    }

    private func open(_ draft: Nip37.Draft) throws -> ComposeViewModel {
        let priv = Schnorr.randomPrivkey()
        let vm = ComposeViewModel(keypair: Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv))))
        vm.loadDraft(draft)
        #expect(vm.currentDraftId == "d")
        return vm
    }

    private func saved(_ vm: ComposeViewModel) throws -> (kind: Int, content: String, tags: [[String]]) {
        try #require(vm.draftNote(relayHints: nil))
    }

    private func published(_ vm: ComposeViewModel, content: String) -> [[String]] {
        vm.tagsForPublish(vm.buildBaseTags(kind: vm.determineKind(), materializedContent: content), content: content)
    }

    /// With each `nostr:` link replaced by what it names: the same person or
    /// note can be written as more than one link.
    private static func linkTargets(_ text: String) -> [String] {
        text.components(separatedBy: " ").flatMap { $0.components(separatedBy: "\n") }.map { word in
            switch Nip19.decodeNostrUri(word) {
            case .profileRef(let pubkey, _): return "person \(pubkey)"
            case .noteRef(let id, let relays, let author): return "note \(id) \(relays) \(author ?? "")"
            default: return word
            }
        }
    }

    // MARK: - The website's drafts

    /// Opened and saved, each is the same note with the same tags. Only the
    /// place of a quote above a picture changes: here it goes last.
    @Test func everyWebDraft_survivesASaveHere() throws {
        for (name, note) in try Self.webDrafts() {
            let after = try saved(open(draft(note.kind, note.content, note.tags)))
            #expect(after.kind == note.kind, "\(name)")
            let expected = name == "quoteFirst" ? "Try this\n\nhttps://x.test/a.jpg\n\n\(Self.quoteLink)" : note.content
            #expect(Self.linkTargets(after.content) == Self.linkTargets(expected), "\(name)")
            for tag in note.tags where tag[0] != "client" && tag[0] != "imeta" {
                // A person's tag may gain a relay hint.
                #expect(after.tags.contains { tag[0] == "p" ? $0.starts(with: tag) : $0 == tag }, "\(name) lost \(tag)")
            }
        }
    }

    /// And once more: a second save changes nothing.
    @Test func savingAgain_changesNothing() throws {
        for (name, note) in try Self.webDrafts() {
            let once = try saved(open(draft(note.kind, note.content, note.tags)))
            let twice = try saved(open(draft(once.kind, once.content, once.tags)))
            #expect(once.content == twice.content, "\(name)")
            #expect(Set(once.tags) == Set(twice.tags) && once.tags.count == twice.tags.count, "\(name)")
        }
    }

    @Test func pictures_comeFromTheLinks_withTheirDetails() throws {
        let vm = try open(web("pictures"))
        #expect(vm.content == "Two pots")
        #expect(vm.attachments.map(\.url) == ["https://x.test/a.jpg", "https://x.test/b.jpg"])
        #expect(vm.attachments.map(\.altText) == ["A red pot", nil])
        #expect(vm.attachments[0].dim == CGSize(width: 800, height: 600))
        let imeta = try saved(vm).tags.filter { $0[0] == "imeta" }
        #expect(imeta[0].contains("x " + String(repeating: "e", count: 64)))
        #expect(imeta.count == 2)

        #expect(try open(web("pictureOnly")).attachments.count == 1)
        let inWords = try open(web("linkInText"))
        #expect(inWords.attachments.isEmpty)
        #expect(inWords.content == "Mirror at https://x.test/a.jpg if the first dies")
    }

    @Test func aQuote_isACard_andIsNotLinkedTwice() throws {
        for name in ["quote", "quoteFirst"] {
            let vm = try open(web(name))
            guard case .quote(let event) = vm.mode else { Issue.record("\(name) is no quote"); continue }
            #expect(event.id == Self.quotedId && event.pubkey == Self.quotedAuthor)
            #expect(vm.content == "Try this")
            #expect(vm.attachments.count == 1)
            #expect(try saved(vm).content.components(separatedBy: "nostr:").count == 2)
        }
    }

    @Test func aPoll_keepsItsLength_andGetsADateOnlyWhenPosted() throws {
        let vm = try open(web("poll"))
        #expect(vm.pollOptions == ["Pho", "Ramen"] && vm.pollType == .multiplechoice)
        #expect(vm.pollDurationPreset == .oneDay)
        let tags = try saved(vm).tags
        #expect(!tags.contains { ["endsAt", "relay"].contains($0[0]) })
        let out = published(vm, content: vm.content)
        #expect(out.contains { $0[0] == "endsAt" })
        #expect(!out.contains { $0[0] == "zc-ends" })

        let open = try open(web("pollOpen"))
        #expect(open.pollLength == nil && !open.pollDurationIsCustom && open.pollEndsAt == nil)
        #expect(open.hasUnsavedContent)
        #expect(try !web("pollOpen").isBlank)
    }

    /// The website also offers two weeks and a month.
    @Test func aPollLengthThatHasNoButton_isKept() throws {
        let saying = { (json: String) in [["option", "o1", "a"], ["option", "o2", "b"], ["polltype", "singlechoice"], ["zc-ends", json]] }
        let vm = try open(draft(1068, "?", saying(#"{"kind":"in","secs":1209600}"#)))
        #expect(vm.pollLength == 1_209_600)
        #expect(try saved(vm).tags.contains(["zc-ends", #"{"kind":"in","secs":1209600}"#]))
        vm.pollIsOpenEnded = true
        #expect(try saved(vm).tags.contains(["zc-ends", #"{"kind":"none"}"#]))

        let end = NostrClock.now() + 5_000
        let dated = try open(draft(1068, "?", saying(#"{"kind":"at","at":\#(end)}"#)))
        #expect(dated.pollDurationIsCustom && dated.pollEndsAtForPublish == end)
        #expect(try saved(dated).tags.contains(["zc-ends", #"{"kind":"at","at":\#(end)}"#]))
        #expect(PollOptionsEditor.label(seconds: 1_209_600) == "14d")
    }

    // MARK: - Who it is for

    @Test func aPantryOrRelaysDraft_isNeverSentOrScheduled() throws {
        for name in ["pantry", "relays"] {
            let vm = try open(web(name))
            for time in [nil, Date().addingTimeInterval(86_400)] {
                vm.scheduleAt = time
                guard case .blocked = vm.publishRoute else { Issue.record("\(name) would be sent"); continue }
                vm.lastError = nil
                vm.publish()
                #expect(!vm.isPublishing && vm.countdownSeconds == nil)
                #expect(vm.lastError != nil)
            }
            vm.content += "!"
            #expect(try saved(vm).tags.contains { $0[0] == "zapcooking-send" && $0[1] == name })
        }
        #expect(try open(web("everyoneAgain")).publishRoute == .now)
    }

    @Test func theSensitiveFlag_keepsItsReasonAndTime_untilItIsChanged() throws {
        let vm = try open(draft(1, "Raw meat", [["content-warning", "blood"], ["zapcooking-sensitive", "on", "7"]]))
        #expect(try saved(vm).tags.contains(["content-warning", "blood"]))
        #expect(published(vm, content: vm.content).contains(["content-warning", "blood"]))
        vm.toggleNsfw()
        let after = try saved(vm).tags
        #expect(!after.contains { $0[0] == "content-warning" })
        let flag = try #require(after.first { $0[0] == "zapcooking-sensitive" })
        #expect(flag[1] == "off" && Int(flag[2])! > 1_700_000_000_000)
    }

    // MARK: - Other apps

    @Test func tagsNobodyHereKnows_areKept_andTheDraftOnesNeverPublished() throws {
        let photo = ["imeta", "url https://x.test/a.jpg", "m image/jpeg", "blurhash LKO2"]
        let odd = [["subject", "Dinner"], ["p", Self.quotedAuthor], ["zapcooking-new", "1"], ["zc-new", "2"]]
        let vm = try open(draft(1, "Look\n\nhttps://x.test/a.jpg", odd + [photo]))
        let tags = try saved(vm).tags
        for tag in odd { #expect(tags.contains(tag)) }
        #expect(tags.filter { $0[0] == "imeta" }.count == 1)
        #expect(tags.contains { $0[0] == "imeta" && $0.contains("blurhash LKO2") })

        let out = published(vm, content: "Look\n\nhttps://x.test/a.jpg")
        #expect(out.contains(["subject", "Dinner"]) && out.contains(["p", Self.quotedAuthor]))
        #expect(!out.contains { $0[0].hasPrefix("zc-") || $0[0].hasPrefix("zapcooking-") })
        #expect(DraftFormat.published([["private-reply", "1"], ["zapcooking-send", "all", "9"], ["t", "a"]]) == [["t", "a"]])

        vm.attachments = []
        #expect(try !saved(vm).tags.contains { $0[0] == "imeta" })
    }

    /// Older Android and iOS versions put the links in `imeta` alone.
    @Test func linksOnlyInImeta_areAttachments_andGoIntoTheContent() throws {
        let vm = try open(draft(1, "Soup", [["imeta", "url https://x.test/a.jpg", "m image/jpeg"]]))
        #expect(vm.content == "Soup" && vm.attachments.count == 1)
        #expect(try saved(vm).content == "Soup\n\nhttps://x.test/a.jpg")
    }

    @Test func quotesNamedOnlyInATag_getALink() throws {
        let q = ["q", Self.quotedId, "wss://nos.lol", Self.quotedAuthor]
        #expect(try saved(open(draft(1, "Try this", [q, ["p", Self.quotedAuthor]]))).content.hasPrefix("Try this\n\nnostr:nevent1"))

        // In a reply, and by address, it is a link in the text.
        let reply = try open(draft(1, "See", [["e", Self.quotedAuthor, "", "reply"], q]))
        #expect(DraftFormat.quotes(in: reply.content) == [Self.quotedId])
        #expect(try saved(reply).tags.contains(q))
        let address = "30023:\(Self.quotedAuthor):stew"
        let article = try open(draft(1, "Cook this", [["q", address]]))
        #expect(DraftFormat.quotes(in: article.content) == [address])
        let after = try saved(article)
        #expect(after.tags.contains(["q", address]) && after.content.components(separatedBy: "nostr:").count == 2)
    }

    @Test func aPrivateReply_opensPrivate_whateverItsTagHolds() throws {
        let tags = [["e", Self.quotedId, "", "reply"], ["p", Self.quotedAuthor], ["private-reply", "1"]]
        #expect(try open(draft(1, "psst", tags)).isPrivate)
        #expect(!ComposeViewModel.canReopen(draft(1, "psst", [["private-reply", "1"]])))
    }

    @Test func recipeOrArticle_isWhatTheWrapperSays() throws {
        func parsed(_ type: String?) -> Nip37.Draft? {
            let tags = [["d", "x"], ["k", "30023"]] + (type.map { [["draft-type", $0]] } ?? [])
            return Nip37.parseDraft(
                wrapper: NostrEvent(id: "w", pubkey: "me", kind: 31234, createdAt: 5, tags: tags, content: "c", sig: ""),
                decryptedJSON: #"{"kind":30023,"content":"a","tags":[["t","zapcooking"]]}"#
            )
        }
        #expect(parsed("recipe")?.isRecipe == true)
        #expect(parsed("article")?.isRecipe == false)
        #expect(parsed(nil)?.isRecipe == true)
    }
}
