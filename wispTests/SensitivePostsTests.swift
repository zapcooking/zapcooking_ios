import Foundation
import Testing
@testable import wisp

@MainActor
struct SensitivePostsTests {
    private func post(_ tags: [[String]], id: String = "1", kind: Int = 22) -> NostrEvent {
        NostrEvent(id: id, pubkey: "a", kind: kind, createdAt: 1, tags: tags, content: "", sig: "")
    }

    /// The app's own composer gives no reason.
    @Test func aWarningCountsWithOrWithoutAReason() {
        #expect(SensitivePosts.reason(post([["t", "food"]])) == nil)
        #expect(SensitivePosts.reason(post([["content-warning"]])) == "")
        #expect(SensitivePosts.reason(post([["content-warning", ""]])) == "")
        #expect(SensitivePosts.reason(post([["content-warning", " Butchering\n"]])) == "Butchering")
        #expect(SensitivePosts.reason(post([["content-warning", String(repeating: "a", count: 500)]]))?.count == 120)
    }

    @Test func showUncoversThatPostOnly() {
        let posts = SensitivePosts()
        let (one, two) = (post([["content-warning", ""]]), post([["content-warning", ""]], id: "2"))
        #expect(posts.isCovered(one) && posts.isCovered(two) && !posts.isCovered(post([], id: "3")))
        posts.show(one)
        #expect(!posts.isCovered(one) && posts.isCovered(two))
    }

    @Test func aLineAboutACoveredClipHasNoneOfItsWords_untilShow() {
        let posts = SensitivePosts()
        let clip = NostrEvent(id: "1", pubkey: "a", kind: 22, createdAt: 1, tags: [["content-warning", ""]], content: "Lunch", sig: "")
        #expect(posts.preview(clip) == "Sensitive content")
        posts.show(clip)
        #expect(posts.preview(clip) == "Lunch")
    }

    @Test func everyKindIsCovered_butNotYetRecipes() {
        let posts = SensitivePosts()
        let marked = [["d", "x"], ["content-warning", ""]]
        #expect([1, 20, 21, 22, 1068, 1111, 6969, 30023, 34235, 34236].allSatisfy { posts.isCovered(post(marked, kind: $0)) })
        let recipe = NostrEvent(id: "2", pubkey: "a", kind: 30023, createdAt: 1, tags: marked + [["t", "zapcooking"]],
                                content: "## Ingredients\n\n- flour\n- water\n\n## Directions\n\n1. Mix.\n2. Bake.", sig: "")
        #expect(RecipeParser.isRecipe(recipe) && !posts.isCovered(recipe))
    }

    @Test func aFreshTileHasNoPictureOrWords_untilShow() {
        func note(_ tags: [[String]]) -> NostrEvent {
            NostrEvent(id: UUID().uuidString, pubkey: "a", kind: 1, createdAt: 1, tags: tags,
                       content: "Lunch https://example.com/a.jpg", sig: "")
        }
        #expect(FreshSpotlightTile.picture(note([])) == "https://example.com/a.jpg")
        let marked = note([["content-warning", ""]])
        #expect(FreshSpotlightTile.picture(marked) == nil)
        #expect(FreshSpotlightTile.words(marked, profiles: [:]) == "Sensitive content")
        SensitivePosts.shared.show(marked)
        #expect(FreshSpotlightTile.picture(marked) != nil)
        #expect(FreshSpotlightTile.words(marked, profiles: [:]) == "Lunch")
    }

    /// Lists load pictures for the posts just off screen. The ids are new ones, because what was
    /// shown and planned is kept for the whole app.
    @Test func nothingLoadsAheadForACoveredClip_untilShow() throws {
        let still = "https://example.com/still.jpg"
        let imeta = ["imeta", "url https://example.com/clip.mp4", "m video/mp4", "image \(still)"]
        let ahead = MediaLookaheadPrefetcher.shared
        let plain = post([imeta], id: "plain-\(UUID().uuidString)")
        let marked = post([imeta, ["content-warning", ""]], id: "marked-\(UUID().uuidString)")
        #expect(ahead.mediaUrls(for: plain) == [still])
        #expect(ahead.mediaUrls(for: marked).isEmpty)
        SensitivePosts.shared.show(marked)
        #expect(ahead.mediaUrls(for: marked) == [still])
    }

    @Test func nothingLoadsAheadForARepostOfACoveredClip() throws {
        func repost(_ tags: [[String]]) throws -> NostrEvent {
            let inner: [String: Any] = ["id": UUID().uuidString, "pubkey": "a", "kind": 22, "created_at": 1,
                                        "tags": tags, "content": "https://example.com/still.jpg Lunch", "sig": ""]
            let content = try JSONSerialization.data(withJSONObject: inner, options: .withoutEscapingSlashes)
            return NostrEvent(id: UUID().uuidString, pubkey: "b", kind: 6, createdAt: 2, tags: [],
                              content: String(decoding: content, as: UTF8.self), sig: "")
        }
        #expect(try MediaLookaheadPrefetcher.shared.mediaUrls(for: repost([])) == ["https://example.com/still.jpg"])
        let marked = try repost([["content-warning", ""]])
        #expect(Nip18.repostedEvent(in: marked)?.kind == 22)
        #expect(MediaLookaheadPrefetcher.shared.mediaUrls(for: marked).isEmpty)
    }

    @Test func aProfilesMediaTabHidesACoveredPostsPicture_untilShow() {
        let pubkey = String(repeating: "a", count: 64)
        let profile = ProfileViewModel(pubkey: pubkey, activeUserPubkey: pubkey)
        let marked = NostrEvent(id: UUID().uuidString, pubkey: pubkey, kind: 1, createdAt: 1, tags: [["content-warning", ""]],
                                content: "https://example.com/a.jpg", sig: "")
        let plain = NostrEvent(id: UUID().uuidString, pubkey: pubkey, kind: 1, createdAt: 2, tags: [],
                               content: "https://example.com/b.jpg", sig: "")
        profile.rootNotes = [plain, marked]
        #expect(profile.mediaItems().map(\.isCovered) == [false, true])
        SensitivePosts.shared.show(marked)
        #expect(profile.mediaItems().map(\.isCovered) == [false, false])
    }

    @Test func theWelcomeScreenUsesNoMarkedPhoto() {
        func photos(_ tags: [[String]]) -> [String] {
            FoodPhotoCache.extractImageUrls(from: ["pubkey": "a", "tags": tags, "content": "Lunch https://example.com/a.jpg"])
        }
        #expect(photos([["t", "food"]]).count == 1)
        #expect(photos([["content-warning"]]).isEmpty && photos([["content-warning", "Butchering"]]).isEmpty)
    }
}
