import Foundation
import Testing
@testable import wisp

/// Where kinds 1 and 1111 mix, a reply shows in the thread even if it doesn't
/// name the conversation root. The shapes are real ones: a kind 1 whose only `e`
/// tag is the comment it answers, and a comment rooted on a note partway down.
@MainActor
@Suite(.serialized)
struct ThreadMixedReplyKindsTests {
    private let cook = ThreadMixedReplyKindsTests.uniqueId()
    private let friend = ThreadMixedReplyKindsTests.uniqueId()

    private static func uniqueId() -> String {
        (UUID().uuidString + UUID().uuidString).replacingOccurrences(of: "-", with: "").lowercased()
    }

    private func event(_ kind: Int, by author: String, at: Int, _ tags: [[String]]) -> NostrEvent {
        NostrEvent(id: Self.uniqueId(), pubkey: author, kind: kind, createdAt: at, tags: tags, content: "x", sig: "")
    }

    private func thread() -> (root: NostrEvent, comment: NostrEvent, reply: NostrEvent) {
        let root = event(1, by: cook, at: 1, [])
        let comment = event(1111, by: friend, at: 2, [
            ["E", root.id, "", cook], ["K", "1"], ["P", cook],
            ["e", root.id, "", cook], ["k", "1"], ["p", cook],
        ])
        let reply = event(1, by: cook, at: 3, [["e", comment.id, "", "root"], ["p", friend]])
        return (root, comment, reply)
    }

    private func viewModel(_ root: NostrEvent) -> ThreadViewModel {
        SafetyFilter.shared.install(.empty)
        DeletionTracker.shared.clear()
        return ThreadViewModel(seedEventId: root.id, authorHint: cook, keypair: Keypair(privkey: "", pubkey: cook))
    }

    @Test func showsUnderTheCommentItAnswers() {
        let (root, comment, reply) = thread()
        let vm = viewModel(root)
        [root, comment].forEach(vm.insertStructural)

        #expect(vm.attachReplyToHeldEvent(reply))
        vm.rebuildSlices()
        #expect(vm.nestedReplies.map(\.id) == [comment.id, reply.id])
        #expect(vm.nestedReplies.map(\.depth) == [0, 1])
        #expect(vm.childCounts[comment.id] == 1)
    }

    @Test func countsTowardTheComment() {
        let (root, comment, reply) = thread()
        let vm = viewModel(root)
        [root, comment].forEach(vm.insertStructural)

        vm.ingestEngagement([reply])
        #expect(vm.engagement[comment.id]?.replies == 1)
    }

    /// A comment that names the note it answers as its root, not the top post.
    private func commentRootedOn(_ note: NostrEvent) -> NostrEvent {
        event(1111, by: friend, at: 4, [["E", note.id], ["K", "1"], ["e", note.id, "", note.pubkey], ["k", "1"]])
    }

    @Test func aCommentRootedPartwayDownShowsAndCounts() {
        let (root, comment, reply) = thread()
        let midThread = commentRootedOn(reply)
        let vm = viewModel(root)
        [root, comment, reply].forEach(vm.insertStructural)

        #expect(vm.attachReplyToHeldEvent(midThread))
        vm.ingestEngagement([midThread])
        vm.rebuildSlices()
        #expect(vm.nestedReplies.map(\.id) == [comment.id, reply.id, midThread.id])
        #expect(vm.engagement[reply.id]?.replies == 1)
    }

    @Test func showsFromTheCacheWithTheRepliesBelowIt() async {
        let (root, comment, reply) = thread()
        let below = commentRootedOn(reply)
        await EventStore.shared.persist([root, comment, reply, below])
        let vm = viewModel(root)

        await vm.seedFromCache()
        vm.rebuildSlices()
        #expect(vm.nestedReplies.map(\.id) == [comment.id, reply.id, below.id])
        #expect(vm.nestedReplies.map(\.depth) == [0, 1, 2])

        _ = await EventStore.shared.removeByAuthor(cook)
        _ = await EventStore.shared.removeByAuthor(friend)
    }

    @Test func aQuoteOrAnUnrelatedReplyIsNotAdded() {
        let (root, comment, _) = thread()
        let vm = viewModel(root)
        [root, comment].forEach(vm.insertStructural)

        let quote = event(1, by: friend, at: 5, [["q", comment.id], ["e", comment.id]])
        let elsewhere = event(1, by: friend, at: 6, [["e", Self.uniqueId(), "", "root"]])
        #expect(!vm.attachReplyToHeldEvent(quote))
        #expect(!vm.attachReplyToHeldEvent(elsewhere))
    }
}
