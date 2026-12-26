import Foundation
import Testing
@testable import wisp

private nonisolated let cook = String(repeating: "a", count: 64)
private nonisolated let stranger = String(repeating: "b", count: 64)
private nonisolated let address = "34236:\(cook):soup"

/// A clip opened on its own, against made-up relays.
@MainActor
struct BitePageTests {
    private nonisolated static func clip(_ id: String = "1", kind: Int = 34236, at: Int = 100) -> NostrEvent {
        NostrEvent(id: id, pubkey: cook, kind: kind, createdAt: at, tags: kind == 34236 ? [["d", "soup"]] : [], content: "", sig: "")
    }

    private nonisolated static func request(_ tags: [[String]], by author: String = cook, at: Int = 200) -> NostrEvent {
        NostrEvent(id: UUID().uuidString, pubkey: author, kind: 5, createdAt: at, tags: tags, content: "", sig: "")
    }

    /// What each relay says, and after how long. One that isn't named never answers.
    private nonisolated final class Relays: @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String: (after: Double, events: [NostrEvent])] = [:]
        private var filters: [String: [NostrFilter]] = [:]

        func answer(_ url: String, after seconds: Double = 0, _ events: [NostrEvent] = []) {
            lock.withLock { answers[url] = (seconds, events) }
        }
        var asked: [String: [NostrFilter]] { lock.withLock { filters } }
        func forget() { lock.withLock { filters = [:] } }

        func ask(_ url: String, _ asked: [NostrFilter]) async -> BiteAnswer {
            let answer = lock.withLock {
                filters[url] = asked
                return answers[url]
            }
            do { try await Task.sleep(for: .seconds(answer?.after ?? 60)) } catch { return BiteAnswer() }
            return BiteAnswer(events: answer?.events ?? [], finished: true)
        }
    }

    private let relays = Relays()
    private let trail = BiteTrail()

    private func page(grace: Double = 0.05, wait: Double = 0.4, known: Bool = false) -> BitePage {
        let relays = relays
        var deletion = BiteDeletion(ask: { url, filters, _ in await relays.ask(url, filters) })
        deletion.grace = grace
        deletion.wait = wait
        return BitePage(deletion, trail: trail, isKnown: { _ in known })
    }

    private func everyoneAnswers() { for source in BitesFeed.sources { relays.answer(source.url) } }

    private func eventually(_ done: () -> Bool) async -> Bool {
        for _ in 0..<400 {
            if done() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    private func look(_ page: BitePage, _ clip: NostrEvent?) -> BitePage.Look { page.look(at: clip, link: address) }

    @Test func aClipNobodyDeletedIsShown_onceTheRelaysHaveAnswered() async {
        everyoneAnswers()
        let page = page()
        let clip = Self.clip()
        #expect(look(page, clip) == .checking)
        await page.check(clip, seenOn: ["wss://link.example"])
        #expect(look(page, clip) == .shown)
        #expect(Set(relays.asked.keys) == Set(BitesFeed.sources.map(\.url) + ["wss://link.example"]))
        let filters = relays.asked["wss://nos.lol"] ?? []
        #expect(filters.allSatisfy { $0.kinds == [5] && $0.authors == [cook] })
        #expect(filters.compactMap(\.eTags) == [[clip.id]] && filters.compactMap(\.aTags) == [[address]])
    }

    @Test func aPlainClipHasNoAddressToAskFor() async {
        everyoneAnswers()
        await page().check(Self.clip(kind: 22), seenOn: [])
        #expect((relays.asked["wss://nos.lol"] ?? []).map(\.aTags) == [nil])
    }

    @Test(arguments: [[["a", address]], [["e", "1"]]])
    func aClipItsCreatorDeletedIsNot(tags: [[String]]) async {
        everyoneAnswers()
        relays.answer("wss://nostr.wine", [Self.request(tags)])
        let page = page(grace: 5, wait: 5)
        await page.check(Self.clip(), seenOn: [])
        #expect(look(page, Self.clip()) == .deleted)
    }

    @Test func aRequestFromAStrangerOrFromBeforeThisVersionDoesNothing() async {
        everyoneAnswers()
        relays.answer("wss://nos.lol", [
            Self.request([["e", "1"], ["a", address]], by: stranger), Self.request([["a", address]], at: 99),
        ])
        let page = page()
        await page.check(Self.clip(), seenOn: [])
        #expect(look(page, Self.clip()) == .shown)
    }

    @Test func aSlowRelayDoesntHoldItBack_andItsLateAnswerTakesItDown() async {
        relays.answer("wss://nos.lol")
        relays.answer("wss://relay.primal.net", after: 1, [Self.request([["e", "1"]])])
        let page = page(wait: 30)
        let clip = Self.clip()
        let check = Task { await page.check(clip, seenOn: []) }
        #expect(await eventually { look(page, clip) == .shown })
        await check.value
        #expect(look(page, clip) == .deleted)
    }

    @Test func whenNoRelayAnswersItIsShown() async {
        let page = page(wait: 0.1)
        let clip = Self.clip()
        let check = Task { await page.check(clip, seenOn: []) }
        #expect(await eventually { look(page, clip) == .shown })
        // Leaving the page ends it, without an answer.
        check.cancel()
        await check.value
        relays.forget()
        let again = Task { await page.check(clip, seenOn: []) }
        #expect(await eventually { !relays.asked.isEmpty })
        #expect(look(page, clip) == .shown, "coming back doesn't start over")
        again.cancel()
    }

    @Test func comingBackAfterAnAnswerAsksNothing() async {
        everyoneAnswers()
        relays.answer("wss://nos.lol", [Self.request([["e", "2"]])])
        let page = page()
        await page.check(Self.clip(), seenOn: [])
        relays.forget()
        await page.check(Self.clip(), seenOn: [])
        #expect(relays.asked.isEmpty && look(page, Self.clip()) == .shown)
        await page.check(Self.clip("2"), seenOn: [])
        #expect(!relays.asked.isEmpty)
        relays.forget()
        await page.check(Self.clip("2"), seenOn: [])
        #expect(relays.asked.isEmpty)
        #expect(look(page, Self.clip("2")) == .deleted && look(page, nil) == .deleted)
        #expect(look(page, Self.clip("3")) == .checking, "a newer version is another one")
    }

    @Test func aDeletionThisPhoneKnowsOfNeedsNoRelay() async {
        let page = page(known: true)
        await page.check(Self.clip(), seenOn: [])
        #expect(look(page, Self.clip()) == .deleted && relays.asked.isEmpty)
    }

    /// The cook's own is gone from the relays as well by then.
    @Test func yourOwnDeletedClipSaysSo_alsoWhenItCantBeFound_andAMissingOneDoesnt() async {
        everyoneAnswers()
        let page = page()
        #expect(look(page, nil) == .shown)
        await page.check(Self.clip(), seenOn: [])
        trail.add(Self.request([["a", address], ["e", "1"], ["k", "34236"]]))
        #expect(look(page, Self.clip()) == .deletedByYou && look(page, nil) == .deletedByYou)
        #expect(page.look(at: nil, link: "1") == .deletedByYou, "by its id")
        #expect(page.look(at: nil, link: "34236") == .shown)
        #expect(page.look(at: Self.clip("9", at: 300), link: address) == .checking, "posted again since")
    }

    @Test func theRelaysALinkNamesAreRemembered_forItsClipOnly() {
        let (clip, plain) = (Self.clip(UUID().uuidString), Self.clip(UUID().uuidString, kind: 22))
        trail.link(to: clip, names: ["wss://a.example"])
        trail.link(to: clip, names: [])
        trail.link(to: Self.clip("n", kind: 1), names: ["wss://b.example"])
        #expect(trail.relays(of: clip) == ["wss://a.example"] && trail.relays(of: plain).isEmpty)
        #expect(trail.relays(of: Self.clip("n", kind: 1)).isEmpty)
    }

    @Test func theLineForOtherAppsIsNotUnderTheTitle() throws {
        func line(_ title: String?, _ alt: String) throws -> String? {
            let event = NostrEvent(
                id: "1", pubkey: Self.cook, kind: 34236, createdAt: 100,
                tags: [["d", "soup"], ["imeta", "url https://a.example/1.mp4", "m video/mp4"], ["alt", alt]]
                    + (title.map { [["title", $0]] } ?? []),
                content: "", sig: ""
            )
            return VideoView.description(try #require(Nip71.metadata(of: event)))
        }
        #expect(try line("Plum cake", "Cooking video: Plum cake") == nil)
        #expect(try line("Plum cake", "Plum cake") == nil)
        #expect(try line(nil, "Cooking video") == nil)
        // What someone wrote for people who can't see it stays.
        #expect(try line("Plum cake", "Hands cut plums on a board") == "Hands cut plums on a board")
        #expect(try line("Plum cake", "Cooking video: with sound") == "Cooking video: with sound")
    }

    @Test func withBitesOffNothingIsAClip() {
        #expect(!BitePage.isClip(Self.clip()) && !BitePage.isClip(Self.clip(kind: 22)) && !BitePage.isClip(nil))
    }
}
