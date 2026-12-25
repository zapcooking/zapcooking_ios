import Foundation
import SwiftUI
import Testing
@testable import wisp

/// The member badge: who gets the chef hat, and what a missing answer must not do.
@MainActor
struct MemberBadgeTests {
    private let ann = String(repeating: "a", count: 64)
    private let bob = String(repeating: "b", count: 64)

    /// A made-up server and clock.
    @MainActor
    private final class World {
        var time = ContinuousClock.now
        var asked: [String] = []
        var answer: (String) async throws -> MemberBadgeAnswer?

        init(_ answer: @escaping (String) async throws -> MemberBadgeAnswer?) {
            self.answer = answer
        }

        lazy var badges = MemberBadges(now: { self.time }) { key in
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

    /// Build spec §4.3: "Cook+" on the US storefront only, "Pro Kitchen" never.
    @Test func labels() {
        #expect(MemberBadge.member.label(isUSStorefront: true) == "Cook+")
        #expect(MemberBadge.member.label(isUSStorefront: false) == "Member")
        #expect(MemberBadge.proKitchen.label(isUSStorefront: true) == "Cook+")
        #expect(MemberBadge.proKitchen.label(isUSStorefront: false) == "Member")
        #expect(MemberBadge.founder.label(isUSStorefront: true) == "Founders Club")
        #expect(MemberBadge.founder.label(isUSStorefront: false) == "Founders Club")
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
