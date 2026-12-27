import Foundation
import Testing
@testable import wisp

/// An edited article is one article: one card in a list, and one delete for every version.
struct ArticleVersionTests {
    private static let me = String(repeating: "a", count: 64)

    private func article(_ id: String, at createdAt: Int, d: String? = "soup", kind: Int = 30023, by author: String = me) -> NostrEvent {
        NostrEvent(id: id, pubkey: author, kind: kind, createdAt: createdAt, tags: d.map { [["d", $0]] } ?? [], content: "", sig: "")
    }

    // MARK: - Deleting

    @Test func deletingAnArticleNamesItsAddressAndEveryKnownVersion() {
        let old = article("old", at: 100), new = article("new", at: 200)
        let others = [
            article("another", at: 100, d: "stew"),
            article("draft", at: 100, kind: 30024),
            article("theirs", at: 100, by: String(repeating: "b", count: 64)),
        ]
        // The phone and the relays can both have the same one.
        #expect(Nip09.deletionTags(for: new, known: [old, new, old] + others) == [
            ["e", "new"], ["a", "30023:\(Self.me):soup"], ["k", "30023"], ["e", "old"],
        ])
    }

    @Test func onlyAnArticlesRealVersionsAreNamed() throws {
        let key = Schnorr.randomPrivkey()
        let author = Hex.encode(try Schnorr.xonlyPubkey(privkey32: key))
        func signed(_ createdAt: Int, d: String = "soup", kind: Int = 30023) throws -> NostrEvent {
            try NostrEvent.sign(privkey32: key, pubkey: author, kind: kind, createdAt: createdAt, tags: [["d", d]], content: "\(createdAt)")
        }
        let (new, old, note, stew) = try (signed(200), signed(100), signed(150, kind: 1), signed(120, d: "stew"))
        // It has the article's address, but the id of another post.
        let odd = NostrEvent(id: note.id, pubkey: author, kind: 30023, createdAt: 900, tags: [["d", "soup"]], content: "", sig: note.sig)
        let known = Nip09.versions(of: new, in: [odd, old, stew, old, note])
        #expect(known.map(\.id) == [old.id])
        #expect(Nip09.deletionTags(for: new, known: known).filter { $0[0] == "e" } == [["e", new.id], ["e", old.id]])
        #expect(Nip09.deletionDate(for: new, known: known, now: 500) == 500)
    }

    @Test func aRequestIsNeverTooLong() {
        let known = (0..<500).map { article("\($0)", at: $0) }
        let tags = Nip09.deletionTags(for: article("new", at: 1000), known: known)
        #expect(tags.filter { $0[0] == "e" }.count == 100)
    }

    @Test func otherPostsAreDeletedAsBefore() {
        // A blank address could be shared by posts that aren't the same.
        for event in [article("1", at: 1, kind: 1), article("1", at: 1, d: nil), article("1", at: 1, d: " ")] {
            #expect(Nip09.deletionTags(for: event, known: [article("2", at: 2, d: nil)]) == Nip09.deletionTagsForEvent(id: "1", kind: event.kind))
            #expect(Nip09.deletionDate(for: event, known: [], now: 500) == 500)
        }
    }

    @Test func theRequestIsAsNewAsTheNewestVersion_butNeverFarAhead() {
        func date(_ newest: Int) -> Int {
            Nip09.deletionDate(for: article("a", at: 100), known: [article("b", at: newest), article("c", at: 9000, d: "stew")], now: 1000)
        }
        #expect(date(900) == 1000)
        #expect(date(1060) == 1060)
        #expect(date(5000) == 1300)
    }

    @MainActor private final class Log {
        var asked = 0
        var signed = 0
        var sent: [NostrEvent] = []
    }

    @MainActor @Test func onlyAPostThatCanBeCheckedIsDeleted() async throws {
        let key = Schnorr.randomPrivkey()
        let me = Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: key)))
        let post = try NostrEvent.sign(privkey32: key, pubkey: me.pubkey, kind: 30023, createdAt: 100, tags: [["d", "soup"]], content: "Soup")
        let changed = NostrEvent(id: post.id, pubkey: me.pubkey, kind: 30023, createdAt: 100, tags: post.tags, content: "Stew", sig: post.sig)
        let log = Log()
        let sender = DeletionSender(
            writeRelays: { _ in log.asked += 1; return ["wss://one.test"] },
            ask: { _, _ in log.asked += 1; return [] },
            sign: { _, tags, reason, date in
                log.signed += 1
                return try NostrEvent.sign(privkey32: key, pubkey: me.pubkey, kind: 5, createdAt: date, tags: tags, content: reason)
            },
            send: { event, _ in log.sent.append(event); return true }
        )
        await #expect(throws: DeletionSender.SendError.unchecked) { try await sender.delete(changed, keypair: me) }
        #expect(log.asked == 0 && log.signed == 0 && log.sent.isEmpty && !sender.isDeleting(changed))

        #expect(try await sender.delete(post, keypair: me))
        #expect(log.signed == 1 && log.sent.count == 1 && !sender.isDeleting(post))
        #expect(log.sent.first?.tags.contains(["e", post.id]) == true && log.sent.first?.tags.contains(["a", "30023:\(me.pubkey):soup"]) == true)
    }

    @MainActor @Test func aSecondDeleteDoesNothingWhileTheFirstGoes_alsoOnAnotherVersion() {
        let author = Hex.encode(Schnorr.randomPrivkey())
        let (old, new) = (article("old", at: 100, by: author), article("new", at: 200, by: author))
        let sender = DeletionSender.shared
        #expect(sender.begin(new) && !sender.begin(new) && !sender.begin(old))
        #expect(sender.isDeleting(old) && !sender.isDeleting(article("another", at: 100, d: "stew", by: author)))
        sender.end(new)
        #expect(!sender.isDeleting(old) && sender.begin(old))
        sender.end(old)
    }

    // MARK: - Lists

    @Test func onlyTheNewestVersionIsInAList() {
        let list = [
            article("new", at: 300), article("note", at: 250, kind: 1), article("old", at: 200),
            article("stew", at: 150, d: "stew"), article("blank 1", at: 140, d: nil), article("blank 2", at: 130, d: nil),
        ]
        #expect(Nip09.withoutOldVersions(list).map(\.id) == ["new", "note", "stew", "blank 1", "blank 2"])
        #expect(Nip09.withoutOldVersions(list.reversed()).map(\.id) == ["blank 2", "blank 1", "stew", "note", "new"])
        // The same second: the lower id.
        #expect(Nip09.withoutOldVersions([article("b", at: 1), article("a", at: 1)]).map(\.id) == ["a"])
        #expect(Nip09.withoutOldVersions([article("a", at: 1), article("b", at: 1)]).map(\.id) == ["a"])
    }

    @MainActor @Test func theSavedVersionsAreFound() async {
        let author = Hex.encode(Schnorr.randomPrivkey())
        func saved(_ d: String, at createdAt: Int) -> NostrEvent {
            article(Hex.encode(Schnorr.randomPrivkey()), at: createdAt, d: d, by: author)
        }
        let (old, new) = (saved("soup", at: 100), saved("soup", at: 200))
        await EventStore.shared.persist([old, new, saved("stew", at: 300)])
        let found = await EventStore.shared.loadVersions(kind: 30023, author: author, dTag: "soup")
        #expect(Set(found.map(\.id)) == [old.id, new.id])
        #expect(await EventStore.shared.loadAddressable(kind: 30023, author: author, dTag: "soup")?.id == new.id)
        await EventStore.shared.removeByAuthor(author)
    }
}
