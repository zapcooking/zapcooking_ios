import Foundation
import Testing
@testable import wisp

/// The website's feed tests, on made-up relays and clips. `PoolBiteRelaysTests` covers forged ones.
@MainActor
struct BitesFeedTests {
    private nonisolated static let now = 1_800_000_000
    private let now = Self.now
    private let ana = String(repeating: "a1", count: 32)
    private let ben = String(repeating: "b2", count: 32)

    private let a = "wss://a.example"
    private let b = "wss://b.example"
    private let c = "wss://c.example"
    private let same = "https://v.example/same.mp4"

    private final class Counter { var made = 0 }
    private let counter = Counter()

    private func event(_ author: String, _ kind: Int, _ at: Int, _ tags: [[String]]) -> NostrEvent {
        counter.made += 1
        let hex = String(counter.made, radix: 16)
        let id = String(repeating: "0", count: 64 - hex.count) + hex
        return NostrEvent(id: id, pubkey: author, kind: kind, createdAt: at, tags: tags, content: "", sig: "")
    }

    private func clip(
        _ d: String? = nil, at: Int? = nil, kind: Int = 34236, by author: String? = nil, url: String? = nil,
        t: [String] = ["foodstr"], warned: Bool = false
    ) -> NostrEvent {
        let n = counter.made + 1
        var tags = kind == 34236 ? [["d", d ?? "clip-\(n)"]] : []
        tags.append(["imeta", "url \(url ?? "https://v.example/\(n).mp4")", "m video/mp4"])
        tags += t.map { ["t", $0] }
        if warned { tags.append(["content-warning", ""]) }
        return event(author ?? ana, kind, at ?? now - n, tags)
    }

    private func deletion(_ tags: [String]..., by author: String? = nil) -> NostrEvent { event(author ?? ana, 5, now, tags) }
    private func address(_ d: String) -> [String] { ["a", "34236:\(ana):\(d)"] }

    private typealias Relay = @Sendable ([NostrFilter]) async -> BiteAnswer

    private nonisolated static func answer(_ events: [NostrEvent]) -> BiteAnswer {
        BiteAnswer(events: events, finished: true, count: events.count, oldest: events.map(\.createdAt).min())
    }

    private nonisolated static func matches(_ filter: NostrFilter, _ event: NostrEvent) -> Bool {
        func tagged(_ name: String, _ wanted: [String]?) -> Bool {
            wanted == nil || event.tags.contains { $0[0] == name && wanted!.contains($0[1]) }
        }
        return filter.kinds?.contains(event.kind) != false && filter.authors?.contains(event.pubkey) != false
            && event.createdAt <= filter.until ?? Int.max
            && tagged("t", filter.tTags) && tagged("d", filter.dTags) && tagged("a", filter.aTags) && tagged("e", filter.eTags)
    }

    /// Holds clips and answers like a relay, newest first and at most `cap` for each filter.
    private func relay(_ held: [NostrEvent], cap: Int = BitesFeed.pageSize) -> Relay {
        { filters in
            Self.answer(filters.flatMap { filter in
                held.filter { Self.matches(filter, $0) }.sorted { $0.createdAt > $1.createdAt }.prefix(cap)
            })
        }
    }
    /// Never answers. Like the real one, it returns when it's cancelled.
    private let silent: Relay = { _ in
        try? await Task.sleep(for: .seconds(3600))
        return BiteAnswer()
    }
    private let dead: Relay = { _ in BiteAnswer() }

    private func feed(_ relays: [(String, Relay)], hidden: HiddenBites = .none) -> BitesFeed {
        let byUrl = Dictionary(uniqueKeysWithValues: relays)
        return BitesFeed(
            hidden: hidden, sources: relays.map { .init(url: $0.0, tags: ["foodstr", "cooking"]) },
            now: { Self.now }, grace: 0.05
        ) { url, filters, _ in await byUrl[url]!(filters) }
    }

    private func ids(_ feed: BitesFeed) async -> [String] { await feed.state.bites.map(\.event.id) }

    private func eventually(_ done: () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await done() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// The ids shown when three relays hold these.
    private func shown(_ held: [NostrEvent]..., hidden: HiddenBites = .none) async -> [String] {
        let relays = [a, b, c].enumerated().map { ($1, relay($0 < held.count ? held[$0] : [])) }
        let feed = feed(relays, hidden: hidden)
        await feed.more(5)
        return await ids(feed)
    }

    @Test func theAgreedRelaysAreRead_andDiVineWithFoodstrAlone() {
        #expect(BitesFeed.sources.map(\.url) == [
            "wss://nos.lol", "wss://relay.nostr.net", "wss://relay.primal.net", "wss://nostr.wine", "wss://relay.divine.video",
        ])
        #expect(BitesFeed.sources.last?.tags == ["foodstr"])
        #expect(BitesFeed.sources.dropLast().allSatisfy { $0.tags == BiteRules.cookingTags })
        #expect(BiteRules.cookingTags.count == 17)
    }

    @Test func aClipFromThreeRelaysShowsOnce_withAllThreeForItsLink() async {
        let clip = clip()
        let feed = feed([(a, relay([clip])), (b, relay([clip])), (c, relay([clip]))])
        await feed.more(5)
        let state = await feed.state
        #expect(state.bites.map(\.event.id) == [clip.id])
        #expect(Set(state.bites.first?.relays ?? []) == [a, b, c])
        #expect(state.bites.first?.relays.count == 3)
        #expect(state.done && state.answered && !state.loading)
    }

    @Test func theNewestVersionShows_whicheverRelayHasIt() async {
        let old = clip("x", at: now - 100), new = clip("x", at: now - 10)
        #expect(await shown([old], [new]) == [new.id])
    }

    @Test func aClipThatLostItsCookingTagGoes_andTheOlderVersionWithIt() async {
        let old = clip("x", at: now - 100)
        // No cooking tag, so only the check before showing can find it.
        let new = clip("x", at: now - 10, t: ["holiday"])
        #expect(await shown([old], [new]) == [])
    }

    @Test func whatTheCreatorDeletedGoes_notWhatSomeoneElseDid() async {
        let gone = clip("gone", at: now - 100), stays = clip("stays", at: now - 100)
        let ids = await shown([gone, stays], [deletion(address("gone")), deletion(address("stays"), ["e", stays.id], by: ben)])
        #expect(ids == [stays.id])
    }

    @Test func ofAKind22ClipAndIts34236Copy_theCopyShows() async {
        let old = clip(at: now - 300, kind: 22, url: same), copy = clip("copy", at: now - 200, url: same)
        #expect(await shown([old], [copy]) == [copy.id])
        #expect(await shown([old]) == [old.id])
    }

    @Test func bothGoWhenTheCopyIsDeletedHiddenOrGetsAWarning() async {
        let old = clip(at: now - 300, kind: 22, url: same), copy = clip("copy", at: now - 200, url: same)
        #expect(await shown([old], [copy], [deletion(address("copy"))]) == [])
        #expect(await shown([old], [copy], [clip("copy", at: now - 100, url: same, warned: true)]) == [])
        #expect(await shown([old], [clip("copy", at: now - 100, url: same, t: [], warned: true)]) == [], "no cooking tag left")
        let again = clip("copy", at: now - 100, url: "https://v.example/b.mp4", warned: true)
        #expect(await shown([old], [copy], [again]) == [], "uploaded again")
        // Only the check before showing turns this one up.
        let quiet = clip("copy", at: now - 200, url: same, t: ["holiday"])
        #expect(await shown([old], [quiet], [deletion(address("copy"))]) == [])
        #expect(await shown([old], [quiet]) == [old.id])

        let theirs = clip(at: now - 300, kind: 22, by: ben, url: same)
        var hidden = HiddenBites.none
        hidden.addresses = ["34236:\(ana):copy"]
        #expect(await shown([old, theirs], [copy], hidden: hidden) == [theirs.id])
    }

    @Test func bothGoWhenTheCopyIsDatedAYearAheadAndDeletedByItsId() async {
        let old = clip(at: now - 300, kind: 22, url: same), far = clip("far", at: now + 365 * 86_400, url: same)
        #expect(await shown([far]) == [])
        #expect(await shown([old], [far], [deletion(address("far"), ["e", far.id])]) == [])
    }

    @Test func someoneElsesCopy_aWarningSinceRemoved_andAnotherClipChangeNothing() async {
        let old = clip(at: now - 300, kind: 22, url: same), copy = clip("copy", at: now - 200, url: same)
        #expect(await shown([old], [clip("copy", at: now - 100, by: ben, url: same, warned: true)]) == [old.id])
        #expect(await shown([old], [copy], [deletion(address("copy"), by: ben)]) == [copy.id])
        let cleared = clip("copy", at: now - 50, url: same)
        #expect(await shown([old], [clip("copy", at: now - 100, url: same, warned: true)], [cleared]) == [cleared.id])
        #expect(await shown([old], [clip("other", at: now - 100, warned: true)]) == [old.id])
    }

    @Test func eachRelayIsPagedOnItsOwn_andTheOrderHolds() async {
        let all = (0..<30).map { clip(at: now - $0 * 10) }
        func paged(_ parity: Int) -> Relay {
            relay(all.enumerated().filter { $0.offset % 2 == parity }.map(\.element), cap: 4)
        }
        let feed = feed([(a, paged(1)), (b, paged(0))])
        await feed.more(3)
        let first = await ids(feed)
        #expect((3..<30).contains(first.count))
        #expect(first == all.prefix(first.count).map(\.id))
        await feed.more(100)
        #expect(await ids(feed) == all.map(\.id))
        #expect(await feed.state.done)
    }

    /// Shown at once, it would sit above clips that are newer, and those would push in later.
    @Test func anOldClipWaitsUntilTheOtherRelaysHaveReadBackThatFar() async {
        let recent = (0..<8).map { clip(at: now - $0 * 10) }, old = clip(at: now - 5000)
        let feed = feed([(a, relay(recent, cap: 4)), (b, relay([old]))])
        await feed.more(3)
        #expect(await ids(feed) == recent.prefix(4).map(\.id))
        await feed.more(10)
        #expect(await ids(feed) == (recent + [old]).map(\.id))
    }

    @Test func aRelayThatFailsOrNeverAnswersDoesntHoldTheOthersBack() async {
        let clip = clip()
        let feed = feed([(a, silent), (b, relay([clip])), (c, dead)])
        await feed.more(1)
        #expect(await ids(feed) == [clip.id])
        #expect(await !feed.state.done, "one hasn't answered")
        await feed.stop()
    }

    @Test func aSlowRelayJoiningInNeverTakesAwayAClipAlreadyShowing() async {
        let showing = [clip(at: now - 100), clip(at: now - 200)]
        let late = clip(at: now - 10)
        let (opened, open) = AsyncStream<Void>.makeStream()
        let slow = relay([late])
        let waited = Waited()
        let joining: Relay = { filters in
            if await waited.first() { for await _ in opened { break } }
            return await slow(filters)
        }
        let feed = feed([(a, relay(showing)), (b, joining)])
        await feed.more(2)
        let before = showing.map(\.id)
        #expect(await ids(feed) == before)

        let watching = Task {
            var seen: [[String]] = []
            for await state in feed.states {
                seen.append(state.bites.map(\.event.id))
                if seen.last == [late.id] + before { break }
            }
            return seen
        }
        open.yield()
        #expect(await eventually { await ids(feed) == [late.id] + before })
        await feed.stop()
        for state in await watching.value { #expect(Set(state).isSuperset(of: before)) }
    }

    private actor Waited {
        private var asked = false
        func first() -> Bool {
            defer { asked = true }
            return !asked
        }
    }

    @Test func noClipsAndNoAnswerAreToldApart() async {
        let empty = feed([(a, relay([])), (b, dead)])
        await empty.more(5)
        var state = await empty.state
        #expect(state.bites.isEmpty && state.done && !state.loading && state.answered)
        let none = feed([(a, dead), (b, dead)])
        await none.more(5)
        state = await none.state
        #expect(state.bites.isEmpty && state.done && !state.loading && !state.answered)
    }

    @Test func aHiddenListThatArrivesLateTakesAClipAway_andGivesItBackWhenItsCleared() async {
        let bad = clip("bad", at: now - 10), good = clip("good", at: now - 20)
        let feed = feed([(a, relay([bad, good]))])
        await feed.more(5)
        #expect(await ids(feed) == [bad.id, good.id])
        var hidden = HiddenBites.none
        hidden.ids = [bad.id]
        await feed.hide(hidden)
        #expect(await ids(feed) == [good.id])
        hidden.pubkeys = [ana]
        await feed.hide(hidden)
        #expect(await ids(feed) == [])
        await feed.hide(.none)
        #expect(await ids(feed) == [bad.id, good.id])
    }

    @Test func aHiddenClipGoesWhileTheRelaysAreSilent() async {
        let short = clip(at: now - 300, kind: 22, url: same), copy = clip("copy", at: now - 200, url: same)
        let quiet = Switch()
        let held = relay([short, copy]), silent = silent
        let relay: Relay = { filters in await quiet.on ? await silent(filters) : await held(filters) }
        let feed = feed([(a, relay)])
        await feed.more(5)
        #expect(await ids(feed) == [copy.id])
        await quiet.turnOn()
        var hidden = HiddenBites.none
        hidden.ids = [copy.id]
        let hiding = Task { await feed.hide(hidden) }
        #expect(await eventually { await ids(feed).isEmpty })
        await feed.stop()
        await hiding.value
    }

    @Test func aHiddenClipGoesWhenNoRelayFinishedItsAnswer() async {
        let clip = clip()
        let feed = feed([(a, { _ in BiteAnswer(events: [clip], count: 1, oldest: clip.createdAt) })])
        await feed.more(5)
        let state = await feed.state
        #expect(state.bites.map(\.event.id) == [clip.id])
        #expect(state.done && !state.answered)
        var hidden = HiddenBites.none
        hidden.ids = [clip.id]
        await feed.hide(hidden)
        #expect(await ids(feed) == [])
    }

    private actor Switch {
        private(set) var on = false
        func turnOn() { on = true }
    }

    @Test func stoppingEndsTheReading() async {
        let feed = feed([(a, silent)])
        let reading = Task { await feed.more(5) }
        #expect(await eventually { await feed.state.loading })
        try? await Task.sleep(for: .milliseconds(50))
        await feed.stop()
        await reading.value
        #expect(await feed.state.bites.isEmpty)
        // And it doesn't start again.
        await feed.more(5)
    }

    @Test func anOddDateFromARelayEndsItsPages() async {
        let good = clip(at: now - 10)
        for date in [0, -1, Int.min] {
            let page = BiteAnswer(events: [good], finished: true, count: BitesFeed.pageSize, oldest: date)
            let relay: Relay = { _ in page }
            let feed = feed([(a, relay)])
            await feed.more(5)
            #expect(await feed.state.done)
            #expect(await ids(feed) == [good.id])
        }
    }

    @Test func aRelayThatSendsTheSameFullPageForEverIsLeft() async {
        let clip = clip()
        let pages = Pages()
        let feed = feed([(a, { filters in
            guard filters.first?.tTags != nil else { return Self.answer([]) }
            // Gives in after a while, so that a fault fails this test and doesn't hang it.
            guard await pages.next() < 50 else { return Self.answer([]) }
            return BiteAnswer(events: [clip], finished: true, count: BitesFeed.pageSize, oldest: clip.createdAt)
        })])
        await feed.more(5)
        #expect(await ids(feed) == [clip.id])
        #expect(await feed.state.done)
        // The first, the same second again, and one from before it.
        #expect(await pages.count == 3)
    }

    private actor Pages {
        private(set) var count = 0
        func next() -> Int {
            count += 1
            return count
        }
    }

    /// More clips than fit in one second's page: it steps past that second.
    @Test func aPageFullOfOneSecondDoesntLoop() async {
        let clips = (0..<BitesFeed.pageSize).map { _ in clip(at: now - 10) } + [clip(at: now - 20)]
        let feed = feed([(a, relay(clips))])
        await feed.more(200)
        #expect(await feed.state.done)
        #expect(await ids(feed).count == clips.count)
    }
}
