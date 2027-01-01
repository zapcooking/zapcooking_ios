import Foundation
import Testing
@testable import wisp

@MainActor
struct HiddenBitesListTests {
    /// The website and the phone's clock.
    @MainActor
    private final class World {
        let defaults: UserDefaults
        var time: TimeInterval = 1_800_000_000
        var answers: [(status: Int, body: String)] = []
        var asked = 0
        /// Holds the answer back until it's called.
        var gate: (() async -> Void)?

        init() {
            defaults = UserDefaults(suiteName: "HiddenBites-\(UUID().uuidString)")!
        }

        func open() -> HiddenBitesList {
            HiddenBitesList(defaults: defaults, now: { self.time }) {
                self.asked += 1
                await self.gate?()
                guard !self.answers.isEmpty else { throw URLError(.notConnectedToInternet) }
                let next = self.answers.removeFirst()
                return (next.status, Data(next.body.utf8))
            }
        }
    }

    private let hour: TimeInterval = 60 * 60

    private func list(_ ids: String..., version: Int = 1) -> String {
        "{\"version\":\(version),\"pubkeys\":[\"ana\"],\"addresses\":[],\"ids\":[\(ids.map { "\"\($0)\"" }.joined(separator: ","))],\"later\":1}"
    }

    @Test func theListIsAskedForWithoutSayingWhoAsks() async {
        #expect(HiddenBitesList.request.url?.absoluteString == "https://zap.cooking/api/bites/hidden")
        #expect(HiddenBitesList.request.allHTTPHeaderFields?.isEmpty != false)
        #expect(!HiddenBitesList.request.httpShouldHandleCookies)

        let world = World()
        world.answers = [(200, list("one"))]
        let hidden = world.open()
        await hidden.refresh()
        #expect(hidden.hidden == HiddenBites(version: 1, pubkeys: ["ana"], addresses: [], ids: ["one"]))
    }

    @Test func theLastGoodCopyHoldsThroughFailuresAndARestart() async {
        let world = World()
        world.answers = [(200, list("one"))]
        await world.open().refresh()
        let bad = [
            (500, list("two")), (304, ""), (200, "<html>"), (200, "{}"),
            (200, "{\"version\":1,\"pubkeys\":[],\"addresses\":[]}"),
            (200, "{\"version\":1,\"pubkeys\":null,\"addresses\":[],\"ids\":[]}"),
            (200, list("two", version: 2)),
        ]
        for answer in bad {
            world.time += 2 * hour
            world.answers = [answer]
            let again = world.open()
            #expect(again.hidden.ids == ["one"], "before asking")
            await again.refresh()
            #expect(again.hidden.ids == ["one"], "\(answer)")
        }
        world.time += 2 * hour
        await world.open().refresh()
        #expect(world.asked == 2 + bad.count, "the last one had no connection")
        #expect(world.open().hidden.ids == ["one"])
    }

    @Test func aGoodCopyLastsAnHour_andAFailureIsTriedAgainAtOnce() async {
        let world = World()
        let hidden = world.open()
        world.answers = [(500, ""), (200, list("one"))]
        await hidden.refresh()
        #expect(hidden.hidden == .none)
        await hidden.refresh()
        #expect(hidden.hidden.ids == ["one"])
        world.time += hour - 1
        await hidden.refresh()
        await world.open().refresh()
        #expect(world.asked == 2)
        world.time += 1
        world.answers = [(200, list("two"))]
        await hidden.refresh()
        #expect(hidden.hidden.ids == ["two"], "one was taken off the list")
    }

    @Test func aClockSetBackDoesntKeepAnOldCopy() async {
        let world = World()
        world.answers = [(200, list("one")), (200, list("two"))]
        await world.open().refresh()
        world.time -= 48 * hour
        let hidden = world.open()
        await hidden.refresh()
        #expect(hidden.hidden.ids == ["two"])
    }

    @Test func aSavedCopyThatCantBeReadIsAskedForAgain() async {
        let world = World()
        world.defaults.set(Data("{".utf8), forKey: HiddenBitesList.listKey)
        world.defaults.set(world.time, forKey: HiddenBitesList.fetchedAtKey)
        world.answers = [(200, list("one"))]
        let hidden = world.open()
        #expect(hidden.hidden == .none)
        await hidden.refresh()
        #expect(hidden.hidden.ids == ["one"])
    }

    @Test func twoScreensAskOnce_andClosingOneDoesntEndIt() async {
        let world = World()
        world.answers = [(200, list("one"))]
        let (opened, open) = AsyncStream<Void>.makeStream()
        world.gate = { for await _ in opened { break } }
        let hidden = world.open()
        let first = Task { await hidden.refresh() }
        while world.asked == 0 { await Task.yield() }
        let second = Task { await hidden.refresh() }
        first.cancel()
        await Task.yield()
        open.yield()
        await second.value
        #expect(world.asked == 1)
        #expect(hidden.hidden.ids == ["one"])
    }
}
