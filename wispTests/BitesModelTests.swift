import Foundation
import Testing
@testable import wisp

@MainActor
struct BitesModelTests {
    private nonisolated static let now = 1_800_000_000
    private let ana = String(repeating: "a1", count: 32)

    private func clip(_ n: Int, _ tags: [[String]] = [], kind: Int = 34236, caption: String = "") -> NostrEvent {
        let own = kind == 34236 ? [["d", "clip-\(n)"]] : []
        let id = String(repeating: "0", count: 60) + String(1000 + n)
        let file = ["imeta", "url https://v.example/\(n).mp4", "m video/mp4"]
        return NostrEvent(
            id: id, pubkey: ana, kind: kind, createdAt: Self.now - n * 10, tags: own + [file, ["t", "foodstr"]] + tags, content: caption, sig: ""
        )
    }

    // MARK: - The list

    private func link(_ event: NostrEvent, _ relays: String...) throws -> NostrUriData {
        let url = try #require(BitesList.shareUrl(Bite(id: "", event: event, relays: relays))).absoluteString
        #expect(url.hasPrefix("https://zap.cooking/n"))
        return try #require(Nip19.decodeNostrUri("nostr:" + url.dropFirst("https://zap.cooking/".count)))
    }

    @Test func aLinkNamesTheClip_andUpToThreeRelays() throws {
        let hints = ["wss://a.example", "wss://b.example", "wss://c.example"]
        let named = try link(clip(1), "ws://plain.example", hints[0], hints[1], hints[2], "wss://d.example")
        guard case .addressRef("clip-1", hints, ana, 34236) = named else {
            Issue.record("\(named)")
            return
        }
        // Relays only replace by `d` for 34236.
        let plain = clip(2, [["d", "soup"]], kind: 22)
        guard case .noteRef(plain.id, ["wss://a.example"], ana) = try link(plain, "wss://a.example") else {
            Issue.record("not a link to the event")
            return
        }
    }

    @Test func aLinkSaysWhichKindItIs() throws {
        let bytes = [UInt8](repeating: 1, count: 32)
        #expect(Nip19.neventEncode(eventId32: bytes, kind: 22) != Nip19.neventEncode(eventId32: bytes))
    }

    @Test func aReportNamesTheClip_soANewerVersionStaysAway() {
        let event = clip(1)
        #expect(BitesList.report(event).coordinate == "34236:\(ana):clip-1")
        #expect(BitesList.report(event).eventId == event.id)
        #expect(BitesList.report(clip(1, kind: 22)).coordinate == nil)
    }

    @Test func whenTheClipOnScreenLeaves_theOneThatTakesItsPlaceShows() {
        func place(_ before: String, _ now: String, _ from: Int) -> Int {
            BitesList.pageAfter(before.map(String.init), now.map(String.init), from: from)
        }
        #expect(place("abc", "ac", 1) == 1, "the next clip")
        #expect(place("abcd", "cd", 1) == 0, "one before it left too")
        #expect(place("abc", "xyac", 1) == 3, "new ones came in front")
        #expect(place("abc", "ab", 2) == 2, "the last clip left: the message")
        #expect(place("ab", "abcd", 2) == 2, "from the message to the first new clip")
        #expect(place("ab", "xabc", 2) == 3, "and not to one already seen")
        #expect(place("", "abc", 0) == 0, "the first clips arrive")
        #expect(place("abc", "", 1) == 0, "all left")
    }

    @Test func theClipOnScreenAndTheNextLoad_andNothingBehindAnotherPage() {
        #expect((0..<5).filter { BitesList.loads($0, page: 1, showing: true) } == [1, 2])
        #expect((0..<5).filter { BitesList.loads($0, page: 1, showing: false) } == [])
    }

    // MARK: - The model

    private final class World {
        var hidden = HiddenBites.none
        var newHidden = HiddenBites.none
        var gone = Set<String>()
        var article: NostrEvent?
        var recipeAsks = 0
        var retries: [Bool] = []
    }

    private actor Asked {
        private(set) var pages = 0
        func page() { pages += 1 }
    }

    private let world = World()
    private let asked = Asked()

    /// One relay, four clips to a page.
    private func model(_ held: [NostrEvent], answers: Bool = true) -> BitesModel {
        let (world, asked) = (world, asked)
        return BitesModel(.init(
            feed: { hidden, retry in
                world.retries.append(retry)
                return BitesFeed(
                    hidden: hidden, sources: [.init(url: "wss://a.example", tags: ["foodstr"])], now: { Self.now }, grace: 0.02
                ) { _, filters, _ in
                    guard answers else { return BiteAnswer() }
                    guard let filter = filters.first, filter.tTags != nil else { return BiteAnswer(finished: true) }
                    await asked.page()
                    let page = Array(held.filter { $0.createdAt <= filter.until ?? .max }.prefix(4))
                    return BiteAnswer(events: page, finished: true, count: page.count, oldest: page.last?.createdAt)
                }
            },
            hidden: { world.hidden },
            refreshHidden: { world.hidden = world.newHidden },
            hides: { world.gone.contains($0.event.id) },
            article: { _ in
                world.recipeAsks += 1
                return world.article
            }
        ))
    }

    private func eventually(_ done: () async -> Bool) async -> Bool {
        for _ in 0..<400 {
            if await done() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    @Test func itReadsOnlyALittleAhead() async {
        let held = (0..<40).map { clip($0) }
        let model = model(held)
        await model.open()
        #expect(await eventually { model.bites.count >= 5 })
        try? await Task.sleep(for: .milliseconds(200))
        let first = await asked.pages
        #expect(first <= 3 && model.bites.count < 15 && !model.ended)
        model.showing(model.bites.count - 1)
        #expect(await eventually { await asked.pages > first })
        for _ in 0..<20 where !model.ended {
            model.showing(model.bites.count)
            try? await Task.sleep(for: .milliseconds(50))
        }
        #expect(model.bites.map(\.event.id) == held.map(\.id))
        #expect(model.ended && model.answered && model.found)
    }

    @Test func whatTheCookHidesOrCantPlayGoes_andItReadsOnPastIt() async {
        let held = (0..<12).map { clip($0) }
        world.gone = Set(held.prefix(8).map(\.id))
        let model = model(held)
        await model.open()
        #expect(await eventually { model.ended })
        #expect(model.bites.map(\.event.id) == held.suffix(4).map(\.id))
        model.skip(model.bites[0].id)
        #expect(model.bites.count == 3)
        world.gone = Set(held.map(\.id))
        model.refresh()
        #expect(model.bites.isEmpty && model.found)
        world.gone = []
        model.refresh()
        #expect(model.bites.count == 11, "a skipped clip stays out")
    }

    @Test func theHiddenListIsAskedForOnOpening_andAppliesAtOnce() async {
        let held = [clip(0), clip(1)]
        world.newHidden.ids = [held[0].id]
        let model = model(held)
        await model.open()
        #expect(await eventually { model.ended && model.bites.map(\.event.id) == [held[1].id] })
    }

    @Test func noAnswerIsTold_andTryAgainStartsOver() async {
        let model = model([clip(0)], answers: false)
        await model.open()
        #expect(await eventually { model.ended })
        #expect(!model.answered && !model.found)
        model.load()
        #expect(!model.ended)
        #expect(world.retries == [false, true])
    }

    private let soup = "## Ingredients\n\n- water\n- leek\n\n## Directions\n\n1. Chop.\n2. Boil."

    private func article(tagged tag: String, _ text: String) -> NostrEvent {
        NostrEvent(
            id: "", pubkey: ana, kind: 30023, createdAt: Self.now, tags: [["d", "soup"], ["title", "Soup"], ["t", tag]], content: text, sig: ""
        )
    }

    @Test func aRecipeIsShownOnceItsFound_andNotAskedForAgain() async {
        let model = model([])
        let event = clip(0, [["a", "30023:\(ana):soup"]])
        #expect(await model.recipe(of: event) == nil)
        world.article = article(tagged: "zapcooking", "Some thoughts on soup.")
        #expect(await model.recipe(of: event) == nil, "an article about food isn't a recipe")
        world.article = article(tagged: "foodstr", soup)
        #expect(await model.recipe(of: event) == nil, "not one the app shows")
        world.article = article(tagged: "zapcooking", soup)
        #expect(await model.recipe(of: event) == BiteRecipe(author: ana, dTag: "soup"))
        #expect(await model.recipe(of: event) != nil)
        #expect(world.recipeAsks == 4)
        #expect(await model.recipe(of: clip(1)) == nil)
    }

    @Test func closingTheScreenEndsTheReading() async {
        weak var gone: BitesModel?
        do {
            let model = model((0..<4).map { clip($0) })
            gone = model
            await model.open()
            #expect(await eventually { model.ended })
        }
        #expect(await eventually { gone == nil })
    }

    @Test func bitesIsOff() { #expect(!FeatureFlags.bitesEnabled) }
}
