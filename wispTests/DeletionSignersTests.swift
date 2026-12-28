import Foundation
import Testing
@testable import wisp

/// Whose request deletes what, and what a phone still knows after a restart or an update. Each
/// test has its own tracker, saved data and accounts. A second tracker over the same data shows
/// what a restart finds.
struct DeletionSignersTests {
    private static let oldKey = "nip09_deleted_event_ids"

    private final class Phone: @unchecked Sendable {
        let me = TestSigner(), second = TestSigner(), author = TestSigner(), stranger = TestSigner()
        let name = "deletions-\(UUID().uuidString)"
        let defaults: UserDefaults
        let file: URL
        let limit: Int
        private(set) var tracker: DeletionTracker

        init(oldIds: [String] = [], limit: Int = DeletionTracker.mostRequests) throws {
            defaults = try #require(UserDefaults(suiteName: name))
            file = FileManager.default.temporaryDirectory.appendingPathComponent(name).appendingPathComponent("requests.json")
            self.limit = limit
            defaults.set([me.pubkey, second.pubkey], forKey: "wisp_accounts")
            if !oldIds.isEmpty { defaults.set(oldIds, forKey: DeletionSignersTests.oldKey) }
            tracker = DeletionTracker(defaults: defaults, file: file, limit: limit)
        }

        deinit {
            UserDefaults().removePersistentDomain(forName: name)
            try? FileManager.default.removeItem(at: file.deletingLastPathComponent())
        }

        /// The app was closed: only what is on disk is left.
        func restart() { tracker = DeletionTracker(defaults: defaults, file: file, limit: limit) }

        /// After what is waiting to be saved has been.
        func saveAndRestart() async {
            await tracker.save()
            restart()
        }

        func hides(_ id: String, by author: TestSigner) -> Bool {
            tracker.isDeletedForEvent(eventId: id, author: author.pubkey)
        }
    }

    private static func id() -> String { Hex.encode(Schnorr.randomPrivkey()) }

    private static func request(_ signer: TestSigner, _ ids: [String], isSigned: Bool = true) -> NostrEvent {
        signer.event(Nip09.kindDeletion, tags: ids.map { ["e", $0] }, isSigned: isSigned)
    }

    // MARK: Who asked

    @Test func onlyTheAuthorsRequestCounts_nowAndAfterARestart() async throws {
        let phone = try Phone(), post = Self.id()
        #expect(phone.tracker.ingest(Self.request(phone.stranger, [post])))
        #expect(!phone.hides(post, by: phone.author))
        await phone.saveAndRestart()
        #expect(!phone.hides(post, by: phone.author))

        #expect(phone.tracker.ingest(Self.request(phone.author, [post])))
        #expect(phone.hides(post, by: phone.author))
        await phone.saveAndRestart()
        #expect(phone.hides(post, by: phone.author))
    }

    @Test func theAuthorsRequestCounts_whenSomeoneElsesComesAfterIt() async throws {
        let phone = try Phone(), post = Self.id()
        phone.tracker.ingest(Self.request(phone.author, [post]))
        phone.tracker.ingest(Self.request(phone.stranger, [post]))
        #expect(phone.hides(post, by: phone.author))
        await phone.saveAndRestart()
        #expect(phone.hides(post, by: phone.author))
    }

    @Test func aRequestForPostsByTwoAuthors_deletesOnlyItsSigners() async throws {
        let phone = try Phone(), own = Self.id(), other = Self.id()
        phone.tracker.ingest(Self.request(phone.author, [own, other]))
        for _ in 0..<2 {
            #expect(phone.hides(own, by: phone.author))
            #expect(!phone.hides(other, by: phone.me))
            await phone.saveAndRestart()
        }
    }

    @Test func aRequestWithoutAValidSignature_isIgnored_liveAndSaved() async throws {
        let phone = try Phone(), post = Self.id()
        let unsigned = Self.request(phone.author, [post], isSigned: false)
        #expect(!phone.tracker.ingest(unsigned))
        await phone.tracker.checkSavedRequests { [unsigned] }
        #expect(!phone.hides(post, by: phone.author))
        // It doesn't stand in the way of the real one.
        #expect(phone.tracker.ingest(Self.request(phone.author, [post])))
        #expect(phone.hides(post, by: phone.author))
    }

    // MARK: Reposts

    /// A repost by `friend` with a signed copy of `post`. Its `p` tag names `named`, or else the author.
    private static func repost(_ post: NostrEvent, by friend: TestSigner, copy: String? = nil, named: TestSigner? = nil) -> NostrEvent {
        friend.event(6, tags: [["e", post.id], ["p", named?.pubkey ?? post.pubkey], ["t", "foodstr"]], content: copy ?? post.toJSON())
    }

    @Test func aRepostGoesWithTheDeletedPostInside_alsoAfterARestart() async throws {
        let phone = try Phone(), friend = TestSigner()
        for author in [phone.me, phone.author] {
            let post = author.event(content: "soup \(Self.id())"), kept = author.event(content: "bread \(Self.id())")
            #expect(!phone.tracker.isDeleted(Self.repost(post, by: friend)))
            #expect(phone.tracker.ingest(Self.request(author, [post.id])))
            for _ in 0..<2 {
                #expect(phone.tracker.isDeleted(post))
                #expect(phone.tracker.isDeleted(Self.repost(post, by: friend)))
                #expect(!phone.tracker.isDeleted(Self.repost(kept, by: friend)))
                await phone.saveAndRestart()
            }
        }
    }

    @Test func onlyTheAuthorsRequestHidesARepost() async throws {
        let phone = try Phone(), friend = TestSigner()
        let post = phone.author.event(content: "soup")
        let reposts = [
            Self.repost(post, by: friend),
            Self.repost(post, by: friend, named: phone.stranger),
            Self.repost(post, by: friend, copy: "", named: phone.stranger),
        ]
        #expect(phone.tracker.ingest(Self.request(phone.stranger, [post.id] + reposts.map(\.id))))
        for _ in 0..<2 {
            for repost in reposts { #expect(!phone.tracker.isDeleted(repost)) }
            await phone.saveAndRestart()
        }
        // Who reposted it can delete the repost, and the post stays.
        phone.tracker.ingest(Self.request(friend, [reposts[0].id, post.id]))
        #expect(phone.tracker.isDeleted(reposts[0]))
        #expect(!phone.tracker.isDeleted(reposts[1]))
        #expect(!phone.tracker.isDeleted(post))
    }

    @Test func anOldId_hidesTheRepostOfAMembersPost_andOfNobodyElses() async throws {
        let phone = try Phone(), friend = TestSigner()
        let mine = phone.me.event(content: "soup"), theirs = phone.author.event(content: "bread")
        phone.defaults.set([mine.id, theirs.id], forKey: Self.oldKey)
        phone.restart()
        // Until the saved requests have been checked, as for the posts themselves.
        #expect(phone.tracker.isDeleted(Self.repost(mine, by: friend)))
        #expect(phone.tracker.isDeleted(Self.repost(theirs, by: friend)))
        await phone.tracker.checkSavedRequests { [] }
        for _ in 0..<2 {
            #expect(phone.tracker.isDeleted(Self.repost(mine, by: friend)))
            #expect(!phone.tracker.isDeleted(Self.repost(theirs, by: friend)))
            await phone.saveAndRestart()
        }
    }

    @Test func theFoodFeedLeavesOutDeletedNotesPollsAndReposts_alsoAfterARestart() async throws {
        let phone = try Phone(), friend = TestSigner()
        for author in [phone.me, phone.author] {
            let note = author.event(1, tags: [["t", "foodstr"]], content: "soup \(Self.id())")
            let poll = author.event(Nip88.kindPoll, tags: [["t", "foodstr"]], content: "soup? \(Self.id())")
            let kept = author.event(1, tags: [["t", "foodstr"]], content: "bread \(Self.id())")
            phone.tracker.ingest(Self.request(phone.stranger, [note.id, poll.id, kept.id]))
            for isDeleted in [false, true, true] {
                let tracker = phone.tracker
                let filter = OnlyFoodFilter(
                    isUserBlocked: { _ in false }, containsMutedWord: { _ in false }, isThreadMuted: { _ in false },
                    isDeleted: { _ in false }, isWotFiltered: { _ in false }, isDeletedByAuthor: { tracker.isDeleted($0) }
                )
                let expected: OnlyFoodFilter.Decision = isDeleted ? .deleted : .accept
                #expect(filter.decideKind1(note) == expected)
                #expect(filter.decidePoll(poll) == expected)
                #expect(filter.decideRepost(Self.repost(note, by: friend)).decision == expected)
                #expect(filter.decideKind1(kept) == .accept)
                #expect(filter.decideRepost(Self.repost(kept, by: friend)).decision == .accept)
                phone.tracker.ingest(Self.request(author, [note.id, poll.id]))
                await phone.saveAndRestart()
            }
        }
    }

    @Test func nobodyKnowsForAPostWithoutAnAuthor() throws {
        let phone = try Phone(), post = Self.id()
        phone.tracker.ingest(Self.request(phone.author, [post]))
        #expect(!phone.tracker.isDeleted(eventId: post, author: nil))
        #expect(phone.tracker.isDeleted(eventId: post, author: phone.author.pubkey))
    }

    // MARK: The update

    @Test func afterTheUpdate_whatMembersDeletedStaysHidden_andSoDoesWhatAuthorsDeleted() async throws {
        let mine = Self.id(), mySecond = Self.id(), theirs = Self.id(), notTheirs = Self.id(), idOnly = Self.id()
        let phone = try Phone(oldIds: [mine, mySecond, theirs, notTheirs, idOnly])
        // Until the saved requests have been checked, everything stays as it was.
        #expect(phone.tracker.isHidingOldIds)
        for id in [mine, mySecond, theirs, notTheirs, idOnly] { #expect(phone.hides(id, by: phone.author)) }

        // No saved request says what the member's own accounts deleted.
        let saved = [Self.request(phone.author, [theirs]), Self.request(phone.stranger, [notTheirs])]
        await phone.tracker.checkSavedRequests { saved }
        for _ in 0..<2 {
            #expect(!phone.tracker.isHidingOldIds)
            #expect(phone.hides(mine, by: phone.me))
            #expect(phone.hides(mySecond, by: phone.second))
            #expect(phone.hides(theirs, by: phone.author))
            #expect(!phone.hides(notTheirs, by: phone.author))
            #expect(!phone.hides(idOnly, by: phone.author))
            await phone.saveAndRestart()
        }
        #expect(phone.defaults.stringArray(forKey: Self.oldKey)?.count == 5, "the old list stays")
    }

    @Test func anAccountAddedLater_keepsWhatItDeleted() async throws {
        let post = Self.id()
        let phone = try Phone(oldIds: [post])
        await phone.tracker.checkSavedRequests { [] }
        let third = TestSigner()
        #expect(!phone.hides(post, by: third))
        phone.defaults.set([phone.me.pubkey, phone.second.pubkey, third.pubkey], forKey: "wisp_accounts")
        #expect(phone.hides(post, by: third))
    }

    @Test func ifTheAppClosesDuringTheFirstCheck_theNextStartBeginsAgain() async throws {
        let theirs = Self.id(), notTheirs = Self.id()
        let phone = try Phone(oldIds: [theirs, notTheirs])
        let saved = [Self.request(phone.author, [theirs]), Self.request(phone.stranger, [notTheirs])]
        // One request is in and saved, but the check hasn't finished.
        await phone.tracker.ingestBatch([saved[0]])
        await phone.saveAndRestart()
        #expect(phone.tracker.isHidingOldIds)
        #expect(phone.hides(notTheirs, by: phone.author))

        await phone.tracker.checkSavedRequests { saved }
        phone.restart()
        #expect(!phone.tracker.isHidingOldIds)
        #expect(phone.hides(theirs, by: phone.author))
        #expect(!phone.hides(notTheirs, by: phone.author))
    }

    @Test func ifTheSavedRequestsCantBeRead_oldIdsKeepHiding() async throws {
        let post = Self.id()
        let phone = try Phone(oldIds: [post])
        await phone.tracker.checkSavedRequests { nil }
        #expect(phone.tracker.isHidingOldIds)
        await phone.saveAndRestart()
        #expect(phone.tracker.isHidingOldIds)
        #expect(phone.hides(post, by: phone.author))
    }

    @Test func aDamagedFile_isLikeNone() async throws {
        let post = Self.id()
        let phone = try Phone(oldIds: [post])
        await phone.tracker.checkSavedRequests { [] }
        try Data("{".utf8).write(to: phone.file)
        phone.restart()
        #expect(phone.tracker.isHidingOldIds)
        let saved = [Self.request(phone.author, [post])]
        await phone.tracker.checkSavedRequests { saved }
        phone.restart()
        #expect(phone.hides(post, by: phone.author))
    }

    // MARK: What stays

    @Test func aPrivatePostDeletedHere_staysDeleted() async throws {
        let phone = try Phone(), post = Self.id()
        phone.tracker.deleteOnThisPhone(post, by: phone.me.pubkey)
        #expect(phone.hides(post, by: phone.me))
        await phone.saveAndRestart()
        await phone.tracker.checkSavedRequests { [] }
        #expect(phone.hides(post, by: phone.me))
        #expect(!phone.hides(post, by: phone.author))
    }

    @Test func whenItIsFull_strangersGoFirst_thenFollows_andOwnNever() async throws {
        let phone = try Phone(limit: 100)
        phone.defaults.set([phone.author.pubkey], forKey: "follow_pubkeys_\(phone.second.pubkey)")
        let mine = (0..<10).map { _ in Self.id() }, theirs = (0..<60).map { _ in Self.id() }
        let first = (0..<30).map { _ in Self.id() }, last = Self.id()
        phone.tracker.ingest(Self.request(phone.me, mine))
        phone.tracker.ingest(Self.request(phone.author, theirs))
        phone.tracker.ingest(Self.request(phone.stranger, first))
        #expect(first.allSatisfy { phone.hides($0, by: phone.stranger) }, "exactly full")

        // One more: the strangers' oldest go, down to 90.
        phone.tracker.ingest(Self.request(phone.stranger, [last]))
        #expect(first.filter { phone.hides($0, by: phone.stranger) } == Array(first.suffix(19)))
        #expect(phone.hides(last, by: phone.stranger))
        #expect(theirs.allSatisfy { phone.hides($0, by: phone.author) })

        // Far more than fits: never the member's own, and the order holds after a restart.
        await phone.saveAndRestart()
        phone.tracker.ingest(Self.request(phone.author, (0..<200).map { _ in Self.id() }))
        #expect(!phone.hides(last, by: phone.stranger))
        #expect(!phone.hides(theirs[0], by: phone.author))
        #expect(mine.allSatisfy { phone.hides($0, by: phone.me) })
        await phone.saveAndRestart()
        #expect(mine.allSatisfy { phone.hides($0, by: phone.me) })
    }

    @Test func anotherAccountLoggingOut_changesNothing_andDeletingEverythingForgetsAll() async throws {
        let old = Self.id(), post = Self.id()
        let phone = try Phone(oldIds: [old])
        await phone.tracker.checkSavedRequests { [] }
        phone.tracker.ingest(Self.request(phone.me, [post]))
        phone.defaults.set([phone.me.pubkey], forKey: "wisp_accounts")
        phone.tracker.stopChecks()
        for _ in 0..<2 {
            #expect(phone.hides(post, by: phone.me))
            #expect(phone.hides(old, by: phone.me))
            await phone.saveAndRestart()
        }

        phone.tracker.clear()
        for _ in 0..<2 {
            #expect(!phone.hides(post, by: phone.me))
            #expect(!phone.hides(old, by: phone.me))
            await phone.saveAndRestart()
        }
    }

    @Test func whatWasStillBeingCheckedWhenEverythingWasDeleted_isNotKept() async throws {
        let phone = try Phone(), post = Self.id()
        let saved = [Self.request(phone.author, [post])]
        await phone.tracker.checkSavedRequests {
            phone.tracker.clear()
            return saved
        }
        #expect(!phone.hides(post, by: phone.author))
        await phone.saveAndRestart()
        #expect(!phone.hides(post, by: phone.author))
    }

    // MARK: The first start

    /// The time is only printed: it differs per machine. The Mac turn writes it down.
    @Test func theFirstStartWithFiveThousandSavedRequests() async throws {
        let ids = (0..<5000).map { _ in Self.id() }
        let phone = try Phone(oldIds: ids)
        let saved = ids.map { Self.request(phone.author, [$0]) }
        let clock = ContinuousClock()
        let first = await clock.measure { await phone.tracker.checkSavedRequests { saved } }
        phone.restart()
        let next = await clock.measure { await phone.tracker.checkSavedRequests { saved } }
        print("5,000 saved requests: first start \(first), next start \(next)")
        #expect(ids.allSatisfy { phone.hides($0, by: phone.author) })
    }
}
