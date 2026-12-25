import Foundation
import SwiftUI
import Testing
@testable import wisp

/// The member badge: who gets the chef hat, and what a missing answer must not do.
@MainActor
struct MemberBadgeTests {
    private let ann = String(repeating: "a", count: 64)
    private let bob = String(repeating: "b", count: 64)

    /// A made-up server, clock and App Store country (the US, unless changed).
    @MainActor
    private final class World {
        var time = ContinuousClock.now
        var asked: [String] = []
        let region = CookPlusRegion()
        var answer: (String) async throws -> MemberBadgeAnswer?

        init(country: String? = "USA", _ answer: @escaping (String) async throws -> MemberBadgeAnswer?) {
            self.answer = answer
            region.apply(countryCode: country)
        }

        lazy var badges = MemberBadges(isUS: { self.region.isUSStorefront }, now: { self.time }) { key in
            self.asked.append(key)
            return try await self.answer(key)
        }

        func open(_ pubkey: String) async {
            await badges.look(pubkey)?.value
        }
    }

    // MARK: - Who gets a badge

    @Test func memberGetsTheHat() async {
        let world = World { _ in MemberBadgeAnswer(active: true, tier: "standard") }
        #expect(world.badges.badge(for: ann) == nil)
        await world.open(ann)
        #expect(world.badges.badge(for: ann) == .member)
        #expect(world.badges.badge(for: ann.uppercased()) == .member)
        #expect(world.badges.badge(for: bob) == nil)
    }

    @Test func founderGetsTheGoldHat() async {
        let world = World { _ in MemberBadgeAnswer(active: true, tier: "founders") }
        await world.open(ann)
        #expect(world.badges.badge(for: ann) == .founder)
    }

    @Test func tiers() {
        for tier in ["founders", "Founder", "genesis_founder", "genesis-founder", "genesis founder"] {
            #expect(MemberBadge(tier: tier) == .founder, "\(tier)")
        }
        for tier in ["pro_kitchen", "pro-kitchen", "Pro Kitchen", "pro"] {
            #expect(MemberBadge(tier: tier) == .proKitchen, "\(tier)")
        }
        for tier in ["standard", "cook_plus", "lifetime", "member", "something_new", "", nil] {
            #expect(MemberBadge(tier: tier) == .member, "\(tier ?? "nil")")
        }
    }

    /// "Pro Kitchen" is never named (build spec §4.3).
    @Test func labels() {
        #expect(MemberBadge.member.label == "Cook+")
        #expect(MemberBadge.proKitchen.label == "Cook+")
        #expect(MemberBadge.founder.label == "Founders Club")
    }

    @Test func expiredAndNeverJoinedGetNothing() async {
        let world = World { [ann] in
            MemberBadgeAnswer(active: false, tier: $0 == ann ? "founders" : "member")
        }
        await world.open(ann)
        await world.open(bob)
        #expect(world.asked == [ann, bob])
        #expect(world.badges.badge(for: ann) == nil)
        #expect(world.badges.badge(for: bob) == nil)
    }

    @Test func badgeGoesAwayOnceTheMembershipHasEnded() async {
        let world = World { _ in MemberBadgeAnswer(active: true, tier: "standard") }
        await world.open(ann)
        world.answer = { _ in MemberBadgeAnswer(active: false, tier: "standard") }
        world.time += MemberBadges.memberWait
        await world.open(ann)
        #expect(world.badges.badge(for: ann) == nil)
    }

    // MARK: - US storefront only (build spec §4.3)

    /// nil is "not known yet".
    @Test(arguments: [nil, "GBR", "CAN", "US", ""] as [String?])
    func notTheUS_noLookupAndNoHat(country: String?) async {
        for tier in ["standard", "founders"] {
            let world = World(country: country) { _ in MemberBadgeAnswer(active: true, tier: tier) }
            await world.open(ann)
            #expect(world.asked.isEmpty)
            #expect(world.badges.badge(for: ann) == nil)
        }
    }

    /// The profile asks again when the country arrives, and the refused first
    /// try must not count as "asked a moment ago".
    @Test func usArrivesLate_thePersonIsLookedUpThen() async {
        let world = World(country: nil) { _ in MemberBadgeAnswer(active: true, tier: "founders") }
        await world.open(ann)
        #expect(world.asked.isEmpty)
        world.region.apply(countryCode: "USA")
        await world.open(ann)
        #expect(world.asked == [ann])
        #expect(world.badges.badge(for: ann) == .founder)
    }

    /// The view is told, so the hat goes without another tap.
    @Test func leavingTheUS_hidesTheHatStraightAway() async {
        let world = World { _ in MemberBadgeAnswer(active: true, tier: "standard") }
        await world.open(ann)
        nonisolated(unsafe) var viewWasTold = false
        let shown = withObservationTracking {
            world.badges.badge(for: ann)
        } onChange: {
            viewWasTold = true
        }
        #expect(shown == .member)

        world.region.apply(countryCode: "GBR")
        #expect(viewWasTold)
        #expect(world.badges.badge(for: ann) == nil)
        world.time += MemberBadges.memberWait
        await world.open(ann)
        #expect(world.asked == [ann])
    }

    @Test func leavingTheUSDuringALookup_showsNoHat() async {
        let (answers, send) = AsyncStream<MemberBadgeAnswer>.makeStream()
        let world = World { _ in
            for await answer in answers { return answer }
            return nil
        }
        let lookup = world.badges.look(ann)
        world.region.apply(countryCode: "GBR")
        send.yield(MemberBadgeAnswer(active: true, tier: "standard"))
        await lookup?.value
        #expect(world.badges.badge(for: ann) == nil)
    }

    // MARK: - No answer is not "not a member"

    @Test func leftOutOrFailed_showsNothingAndIsAskedAgainSoon() async {
        let noAnswers: [(String) async throws -> MemberBadgeAnswer?] = [
            { _ in nil },
            { _ in MemberBadgeAnswer(active: nil, tier: "standard") },
            { _ in throw URLError(.notConnectedToInternet) },
        ]
        for noAnswer in noAnswers {
            let world = World(noAnswer)
            await world.open(ann)
            #expect(world.badges.badge(for: ann) == nil)

            world.answer = { _ in MemberBadgeAnswer(active: true, tier: "standard") }
            world.time += MemberBadges.noAnswerWait - .milliseconds(1)
            await world.open(ann)
            #expect(world.asked.count == 1)
            world.time += .milliseconds(1)
            await world.open(ann)
            #expect(world.badges.badge(for: ann) == .member)
        }
    }

    @Test func noAnswerLater_keepsTheBadge() async {
        let world = World { _ in MemberBadgeAnswer(active: true, tier: "founders") }
        await world.open(ann)
        world.answer = { _ in nil }
        world.time += MemberBadges.memberWait
        await world.open(ann)
        #expect(world.badges.badge(for: ann) == .founder)
        world.answer = { _ in throw URLError(.timedOut) }
        world.time += MemberBadges.memberWait
        await world.open(ann)
        #expect(world.badges.badge(for: ann) == .founder)
        #expect(world.asked.count == 3)
    }

    // MARK: - Two profiles, and few requests

    @Test func lateAnswerLandsOnItsOwnProfile() async {
        let (annsAnswer, sendAnns) = AsyncStream<MemberBadgeAnswer>.makeStream()
        let world = World { [ann] key in
            guard key == ann else { return MemberBadgeAnswer(active: false, tier: "member") }
            for await answer in annsAnswer { return answer }
            return nil
        }
        let first = world.badges.look(ann)
        await world.open(bob)
        #expect(world.badges.badge(for: bob) == nil)

        sendAnns.yield(MemberBadgeAnswer(active: true, tier: "founders"))
        await first?.value
        #expect(world.badges.badge(for: ann) == .founder)
        #expect(world.badges.badge(for: bob) == nil)
    }

    @Test func asksOnceWhileWaiting_andNotAgainUntilTheAnswerIsOld() async {
        let world = World { _ in MemberBadgeAnswer(active: true, tier: "standard") }
        let first = world.badges.look(ann)
        #expect(world.badges.look(ann.uppercased()) == nil)
        await first?.value
        #expect(world.asked == [ann])

        world.time += MemberBadges.memberWait - .milliseconds(1)
        await world.open(ann)
        #expect(world.asked.count == 1)
        world.time += .milliseconds(1)
        await world.open(ann)
        #expect(world.asked.count == 2)
    }

    @Test func notAMemberIsAskedAgainAfterAMinute() async {
        let world = World { _ in MemberBadgeAnswer(active: false, tier: "member") }
        await world.open(ann)
        world.time += MemberBadges.notAMemberWait - .milliseconds(1)
        await world.open(ann)
        #expect(world.asked.count == 1)
        world.time += .milliseconds(1)
        await world.open(ann)
        #expect(world.asked.count == 2)
    }

    @Test func neverAsksAboutSomethingThatIsntAPublicKey() async {
        let world = World { _ in MemberBadgeAnswer(active: true, tier: "standard") }
        for bad in ["", "npub1abc", String(repeating: "z", count: 64), ann + "a"] {
            await world.open(bad)
        }
        #expect(world.asked.isEmpty)
    }

    // MARK: - The website's answer

    @Test func readsTheWebsitesAnswer_andTellsLeftOutFromNotAMember() throws {
        let json = """
        {"\(ann)":{"active":true,"state":"active","tier":"founders","expiresAt":"2036-12-24T00:00:00.000Z","status":"active"},
         "\(bob)":{"active":false,"state":"inactive","tier":"member"}}
        """
        let answers = try ZapCookingApi.decode(Data(json.utf8), as: [String: MemberBadgeAnswer].self)
        #expect(answers[ann] == MemberBadgeAnswer(active: true, tier: "founders"))
        #expect(answers[bob] == MemberBadgeAnswer(active: false, tier: "member"))
        #expect(answers[String(repeating: "c", count: 64)] == nil)
    }

    /// The address names the profile that was opened, and the server lets the
    /// answer be cached. The first half shows the check can tell.
    @Test(.timeLimit(.minutes(1))) func leavesNothingInTheWebCache() async throws {
        let cache = URLCache(memoryCapacity: 1 << 20, diskCapacity: 0)
        let cached = URLSessionConfiguration.default
        cached.urlCache = cache
        for (config, isKept) in [(cached, true), (HttpClientFactory.untracedConfiguration, false)] {
            let key = String(repeating: isKept ? "d" : "e", count: 64)
            config.protocolClasses = [MembershipStub.self]
            let client = URLSession(configuration: config)
            defer { client.invalidateAndCancel() }

            let answer = try await ZapCookingApi.getMemberBadgeAnswer(pubkeyHex: key, client: client)
            #expect(answer == MemberBadgeAnswer(active: true, tier: "standard"))

            let request = URLRequest(url: URL(string: "https://zap.cooking/api/membership?pubkeys=\(key)")!)
            for _ in 0..<50 where isKept && cache.cachedResponse(for: request) == nil {
                try await Task.sleep(for: .milliseconds(20))
            }
            #expect((config.urlCache?.cachedResponse(for: request) != nil) == isKept)
            #expect(URLCache.shared.cachedResponse(for: request) == nil)
        }
        // And that is the client the app really uses.
        let real = ZapCookingApi.memberBadgeClient.configuration
        #expect(real.urlCache == nil)
        #expect(real.httpCookieStorage == nil)
        #expect(real.requestCachePolicy == .reloadIgnoringLocalCacheData)
    }

    // MARK: - The drawing

    /// The hat fills the same box as the website's path.
    @Test func hatOutline() {
        let box = ChefHat.hat.boundingRect
        #expect(abs(box.midX - 12) < 0.01)
        #expect(abs(box.maxY - 21.8) < 0.01)
        #expect(ChefHat.hat.contains(CGPoint(x: 12, y: 3)))
        #expect(ChefHat.hat.contains(CGPoint(x: 4, y: 10)))
        #expect(ChefHat.hat.contains(CGPoint(x: 20, y: 10)))
        #expect(!ChefHat.hat.contains(CGPoint(x: 3, y: 18)))
        #expect(!ChefHat.hat.contains(CGPoint(x: 2, y: 2)))
    }
}

/// Answers every lookup with "a member", and lets it be cached as the server does.
nonisolated private final class MembershipStub: URLProtocol, @unchecked Sendable {
    override static func canInit(with request: URLRequest) -> Bool { true }
    override static func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        guard let url = request.url, let key = url.query()?.split(separator: "=").last else { return }
        let headers = ["Cache-Control": "private, max-age=60", "Content-Type": "application/json"]
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1", headerFields: headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .allowed)
        client?.urlProtocol(self, didLoad: Data(#"{"\#(key)":{"active":true,"tier":"standard"}}"#.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}
