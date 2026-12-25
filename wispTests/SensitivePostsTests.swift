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

    @Test func bothKindsOfClipAreCovered_andNothingElseYet() {
        let posts = SensitivePosts()
        let marked = [["d", "x"], ["content-warning", ""]]
        #expect([22, 34236].allSatisfy { posts.isCovered(post(marked, kind: $0)) })
        #expect(![1, 20, 21, 30023, 34235].contains { posts.isCovered(post(marked, kind: $0)) })
    }
}
