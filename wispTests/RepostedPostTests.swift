import Foundation
import Testing
@testable import wisp

/// Which post a repost shows. Every account and post is made up, with real signatures.
@MainActor
struct RepostedPostTests {
    private let author = TestSigner(), other = TestSigner(), friend = TestSigner()

    private func repost(of post: NostrEvent, copy: String, tags: [[String]]? = nil) -> NostrEvent {
        friend.event(6, tags: tags ?? [["e", post.id], ["p", post.pubkey]], content: copy)
    }

    private func changed(_ post: NostrEvent, id: String? = nil, pubkey: String? = nil, content: String? = nil) -> String {
        NostrEvent(id: id ?? post.id, pubkey: pubkey ?? post.pubkey, kind: post.kind, createdAt: post.createdAt,
                   tags: post.tags, content: content ?? post.content, sig: post.sig).toJSON()
    }

    @Test func aSignedCopyIsUsed() {
        let post = author.event(tags: [["t", "soup"]], content: "tomato \"soup\"\n🍅")
        for tags in [nil, []] as [[[String]]?] {
            let wrapper = repost(of: post, copy: post.toJSON(), tags: tags)
            for _ in 0..<2 { #expect(RepostedPost.copy(in: wrapper)?.content == post.content) }
            #expect(RepostedPost.reference(in: wrapper)?.id == post.id)
            #expect(RepostedPost.reference(in: wrapper)?.pubkey == author.pubkey)
        }
    }

    @Test func withoutAUsableCopy_theTagsSayWhichPost() {
        let post = author.event(content: "soup"), second = author.event(content: "bread")
        let copies = [
            "", "hello", "{}",
            changed(post, content: "something else"),
            changed(post, pubkey: other.pubkey),
            changed(second, id: post.id),
            changed(post, id: post.id.uppercased()),
            author.event(content: "soup", isSigned: false).toJSON(),
            second.toJSON(), // signed, but not the post that is named
        ]
        for copy in copies {
            let wrapper = repost(of: post, copy: copy)
            for _ in 0..<2 { #expect(RepostedPost.copy(in: wrapper) == nil, "\(copy)") }
            #expect(RepostedPost.reference(in: wrapper)?.id == post.id)
            #expect(RepostedPost.reference(in: wrapper)?.pubkey == author.pubkey)
        }
    }

    @Test func otherKindsHoldNoCopy() {
        let post = author.event(content: "soup")
        #expect(RepostedPost.copy(in: friend.event(1, content: post.toJSON())) == nil)
        #expect(RepostedPost.reference(in: friend.event(6)) == nil)
    }

    @Test func aFetchedOriginalIsCheckedToo() {
        let post = author.event(content: "soup"), second = author.event(content: "bread")
        #expect(RepostedPost.original(post, id: post.id)?.content == "soup")
        #expect(RepostedPost.original(second, id: post.id) == nil)
        #expect(RepostedPost.original(NostrEvent.fromJSON(changed(post, content: "bread")), id: post.id) == nil)
        #expect(RepostedPost.original(nil, id: post.id) == nil)
    }

    // MARK: Where it is used

    @Test func theFoodFeedShowsOnlySignedCopies() {
        let filter = OnlyFoodFilter(
            isUserBlocked: { _ in false }, containsMutedWord: { _ in false }, isThreadMuted: { _ in false },
            isDeleted: { _ in false }, isWotFiltered: { _ in false }
        )
        let post = author.event(tags: [["t", "foodstr"]], content: "soup")
        let genuine = filter.decideRepost(repost(of: post, copy: post.toJSON()))
        #expect(genuine.decision == .accept)
        #expect(genuine.inner?.id == post.id)
        let other = filter.decideRepost(repost(of: post, copy: changed(post, content: "bread")))
        #expect(other.decision == .unparseable)
        #expect(other.inner == nil)
    }

    @Test func aProfilesMediaComesOnlyFromSignedCopies() {
        let post = author.event(content: "https://example.com/soup.jpg")
        let model = ProfileViewModel(pubkey: friend.pubkey, activeUserPubkey: other.pubkey)
        model.rootNotes = [
            repost(of: post, copy: post.toJSON()),
            repost(of: post, copy: changed(post, content: "https://example.com/bread.jpg")),
        ]
        #expect(model.mediaItems().map(\.url) == ["https://example.com/soup.jpg"])
        #expect(model.mediaItems().map(\.sourceEventId) == [post.id])
    }

    @Test func aDeletionTakesAwayTheRepostOfThatPost() {
        let post = author.event(content: "soup"), second = other.event(content: "bread")
        let wrapper = repost(of: post, copy: second.toJSON())
        #expect(FeedViewModel.matchesDeletion(feedEvent: wrapper, deletedIds: [post.id], deletionAuthor: author.pubkey))
        #expect(!FeedViewModel.matchesDeletion(feedEvent: wrapper, deletedIds: [second.id], deletionAuthor: other.pubkey))
    }
}
