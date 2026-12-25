import Foundation
import Testing
@testable import wisp

/// Which comments show under a recipe, and in what order. All comments are made up.
struct RecipeCommentsTests {
    private static let cook = String(repeating: "c", count: 64)
    private static let ann = String(repeating: "a", count: 64)
    private static let bob = String(repeating: "b", count: 64)
    private static let recipe = "30023:\(cook):pasta"

    private static func comment(
        _ text: String, _ at: Int, by: String = ann, parent: NostrEvent? = nil, root: String = recipe, id: String? = nil
    ) -> NostrEvent {
        let top = [["a", root], ["k", "30023"], ["p", cook], ["e", String(repeating: "e", count: 64)]]
        let tags = [["A", root], ["K", "30023"], ["P", cook]]
            + (parent.map { [["e", $0.id], ["k", "1111"], ["p", $0.pubkey]] } ?? top)
        return NostrEvent(id: id ?? "id-\(text)", pubkey: by, kind: 1111, createdAt: at, tags: tags, content: text, sig: "")
    }

    private let first = Self.comment("first", 10)
    private let second = Self.comment("second", 20)
    private var reply: NostrEvent { Self.comment("reply", 40, by: Self.bob, parent: first) }
    private var under: NostrEvent { Self.comment("under reply", 50, parent: reply) }
    private var all: [NostrEvent] { [under, second, reply, first] }

    private func shown(_ rows: [RecipeComments.Row]) -> [String] { rows.map { "\($0.depth) \($0.event.content)" } }

    @Test func oldestFirst_withRepliesUnderWhatTheyAnswer() {
        let rows = RecipeComments.arrange(all)
        #expect(shown(rows) == ["0 first", "1 reply", "2 under reply", "0 second"])
        #expect(rows.map(\.answers) == [nil, Self.ann, Self.bob, nil])
    }

    @Test func longThreads_areNotFoldedAway() {
        let many = (1...30).map { Self.comment("\($0)", 100 + $0, by: Self.bob, parent: first) }
        var deep = [second]
        for i in 1...2000 { deep.append(Self.comment("deep \(i)", 200 + i, parent: deep.last)) }
        #expect(RecipeComments.arrange(many + deep + [first]).count == 30 + 2001 + 1)
    }

    @Test func aComment_belongsOnlyToTheRecipeItNames() {
        #expect(RecipeComments.belongsTo(first, coordinate: Self.recipe))
        #expect(!RecipeComments.belongsTo(Self.comment("x", 1, root: Self.recipe + "-2"), coordinate: Self.recipe))
        #expect(!RecipeComments.belongsTo(Self.comment("x", 1, root: "30023:\(Self.bob):pasta"), coordinate: Self.recipe))
        let note = NostrEvent(
            id: "n", pubkey: Self.ann, kind: 1, createdAt: 1, tags: [["A", Self.recipe]], content: "", sig: ""
        )
        #expect(!RecipeComments.belongsTo(note, coordinate: Self.recipe))
    }

    @Test func aRecipeId_canContainColons() {
        let id = "https://example.com/pasta?a=b"
        let address = RecipeComments.coordinate(author: Self.cook, dTag: id)
        #expect(address == "30023:\(Self.cook):\(id)")
        #expect(RecipeComments.belongsTo(Self.comment("x", 1, root: address), coordinate: address))
    }

    @Test func aBlockedComment_goesWithEveryReplyUnderIt() {
        #expect(shown(RecipeComments.arrange(all, blocked: .init(authors: [Self.bob]))) == ["0 first", "0 second"])
        #expect(shown(RecipeComments.arrange(all, blocked: .init(ids: [first.id]))) == ["0 second"])
    }

    @Test func repliesToABlockedComment_goAlsoWhenNoRelaySentIt() {
        let without = [under, second, first]
        #expect(shown(RecipeComments.arrange(without, blocked: .init(ids: [reply.id]))) == ["0 first", "0 second"])
        #expect(shown(RecipeComments.arrange(without, blocked: .init(authors: [Self.bob]))) == ["0 first", "0 second"])
        let kept = RecipeComments.arrange(without)
        #expect(shown(kept) == ["0 first", "0 second", "0 under reply"])
        // It still says who it answers.
        #expect(kept.last?.answers == Self.bob)
    }

    @Test func repliesToAHiddenComment_stayUnderTheNearestOneAbove() {
        let rows = RecipeComments.arrange(all) { $0.id == reply.id }
        #expect(shown(rows) == ["0 first", "1 under reply", "0 second"])
        #expect(rows[1].answers == Self.bob)
    }

    @Test func commentsThatAnswerEachOther_neitherHangNorDisappear() {
        func made(_ id: String, _ parent: String) -> NostrEvent {
            NostrEvent(
                id: id, pubkey: Self.ann, kind: 1111, createdAt: 1,
                tags: [["A", Self.recipe], ["e", parent], ["k", "1111"]], content: id, sig: ""
            )
        }
        let rows = RecipeComments.arrange([made("1", "2"), made("2", "1"), made("3", "3"), first], blocked: .init(ids: ["x"]))
        #expect(Set(rows.map(\.id)) == ["1", "2", "3", first.id])
        #expect(rows.count == 4)
    }

    @Test @MainActor func theRequest_namesTheRecipeWithACapitalA() {
        let json = NostrFilter(kinds: [1111], capitalATags: [Self.recipe]).toJSON()
        #expect(json.contains("\"#A\":[\"\(Self.recipe)\"]"))
        #expect(!json.contains("\"#a\""))
    }

    @Test func theHeading_countsTheCommentsShown() {
        #expect(RecipeCommentsText.title(count: 0) == "Comments")
        #expect(RecipeCommentsText.title(count: 3) == "Comments (3)")
    }

    /// Turning it on needs Seth's yes.
    @Test func commentsAreSwitchedOff() {
        #expect(!FeatureFlags.recipeCommentsEnabled)
    }
}

@MainActor
struct CommentBlockListTests {
    private final class Site {
        var now: TimeInterval = 0
        var asked = 0
        var answer: ZapCookingBlockLists? = ZapCookingBlockLists(blockedPubkeys: ["AB"], blockedEventIds: ["CD"])
        let defaults: UserDefaults
        private let suite = "comment-block-list-\(UUID().uuidString)"
        init() { defaults = UserDefaults(suiteName: suite)! }
        deinit { UserDefaults().removePersistentDomain(forName: suite) }

        @MainActor func list() -> CommentBlockList {
            CommentBlockList(defaults: defaults, now: { self.now }, fetch: {
                self.asked += 1
                guard let answer = self.answer else { throw URLError(.notConnectedToInternet) }
                return answer
            })
        }
    }

    private let good = RecipeComments.Blocked(authors: ["ab"], ids: ["cd"])

    @Test func theLastGoodCopy_staysWhenTheSiteIsDown_alsoAfterARestart() async {
        let site = Site()
        let list = site.list()
        await list.refresh()
        #expect(list.blocked == good)
        site.answer = nil
        site.now = 120
        await list.refresh()
        #expect(list.blocked == good)
        let restarted = site.list()
        #expect(restarted.blocked == good)
        await restarted.refresh()
        #expect(restarted.blocked == good)
        #expect(site.asked == 3)
    }

    @Test func asksOnceAMinute_andAgainRightAfterAFailure() async {
        let site = Site()
        let list = site.list()
        site.answer = nil
        await list.refresh()
        site.answer = ZapCookingBlockLists(blockedPubkeys: [], blockedEventIds: [])
        await list.refresh()
        await list.refresh()
        #expect(site.asked == 2)
        site.now = 60
        await list.refresh()
        #expect(site.asked == 3)
    }

    @Test func someoneTakenOffTheList_showsAgain() async {
        let site = Site()
        let list = site.list()
        await list.refresh()
        site.now = 60
        site.answer = ZapCookingBlockLists(blockedPubkeys: [], blockedEventIds: [])
        await list.refresh()
        #expect(list.blocked == RecipeComments.Blocked())
        #expect(site.list().blocked == RecipeComments.Blocked())
    }

    /// Read as empty lists, it would wipe the good copy.
    @Test func anAnswerWithoutTheLists_isAFailure() throws {
        #expect(throws: (any Error).self) {
            try ZapCookingApi.decode(Data("{}".utf8), as: ZapCookingBlockLists.self)
        }
        let whole = #"{"blockedPubkeys":["ab"],"blockedEventIds":[],"blockedNaddrs":["x"],"blockedKeywords":["y"]}"#
        #expect(try ZapCookingApi.decode(Data(whole.utf8), as: ZapCookingBlockLists.self).blockedPubkeys == ["ab"])
    }
}
