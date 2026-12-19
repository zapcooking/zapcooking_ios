import Foundation
import Testing
@testable import wisp

/// The event envelope, with real encryption and signatures from throwaway keys.
/// Nothing here touches the network.
struct MealPlanEventsTests {

    private let week = "2026-W29"

    private func account() throws -> Keypair {
        let priv = Schnorr.randomPrivkey()
        return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
    }

    private func samplePlan() -> MealPlan {
        let plan = PlannerMutations.setSlot(
            MealPlanSchema.empty(weekId: week), .mon, .dinner,
            to: PlannerMutations.recipeSlot(a: "30023:abc:shakshuka", title: "Shakshuka")
        )
        return PlannerMutations.stampForPublish(plan, now: 1_789_000_000, replacing: 1_789_000_500)
    }

    private func signed(_ plaintext: String, by keypair: Keypair) async throws -> NostrEvent {
        let content = try await Signer.nip44Encrypt(keypair: keypair, peerPubkey: keypair.pubkey, plaintext: plaintext)
        return try await Signer.sign(keypair: keypair, kind: MealPlanEvents.kind,
                                     tags: MealPlanEvents.tags(for: week), content: content, createdAt: 1)
    }

    @Test func savedWeekReadsBackAndShowsRelaysOnlyTheWeek() async throws {
        let me = try account(), plan = samplePlan()
        let event = try await MealPlanEvents.make(plan, keypair: me)
        #expect(event.kind == 30078)
        #expect(event.tags == [["d", "mealplan-2026-W29"], ["client", "Zap Cooking"]])
        #expect(event.createdAt == plan.updatedAt)
        #expect(event.createdAt > 1_789_000_500)
        #expect(event.pubkey == me.pubkey)
        #expect(event.hasValidSignature())
        #expect(Nip44.isV2Ciphertext(event.content))
        #expect(!event.content.contains("shakshuka"))
        #expect(MealPlanEvents.weekId(of: event) == week)
        #expect(try await MealPlanEvents.decrypt(event, weekId: week, keypair: me) == .ok(plan))
    }

    /// The contract fixes the tags, so the "client tag" setting can't drop one.
    @Test func tagsAreExactlyDAndClient() {
        #expect(MealPlanEvents.tags(for: week) == [["d", "mealplan-2026-W29"], ["client", "Zap Cooking"]])
    }

    @Test func aNewerAppsWeekIsNeverWrittenBack() async throws {
        let me = try account()
        var json = samplePlan().json
        json["schemaVersion"] = .int(2)
        await #expect(throws: MealPlanEvents.EventError.readOnly) {
            try await MealPlanEvents.make(MealPlan(json: json), keypair: me)
        }
        json["schemaVersion"] = .int(1)
        json["week"] = .string("junk")
        await #expect(throws: MealPlanEvents.EventError.invalidWeek) {
            try await MealPlanEvents.make(MealPlan(json: json), keypair: me)
        }
    }

    @Test func unreadableEventsAreFailuresNotEmptyWeeks() async throws {
        let me = try account(), other = try account()
        let good = try await MealPlanEvents.make(samplePlan(), keypair: me)
        func replacing(_ content: String) -> NostrEvent {
            NostrEvent(id: good.id, pubkey: good.pubkey, kind: good.kind, createdAt: good.createdAt,
                       tags: good.tags, content: content, sig: good.sig)
        }
        let events = [
            replacing(""), replacing("not ciphertext"), replacing(#"{"days":{}}"#),
            replacing(String(good.content.dropLast(8)) + "AAAAAAA="),
            try await signed("{not json", by: me), try await signed("[]", by: me),
            try await MealPlanEvents.make(samplePlan(), keypair: other),
        ]
        for (index, event) in events.enumerated() {
            guard case .decryptFailed = try await MealPlanEvents.decrypt(event, weekId: week, keypair: me) else {
                Issue.record("event \(index) was read as a plan"); continue
            }
        }
    }

    @Test func onlyMealPlanEventsHaveAWeek() {
        func event(kind: Int, _ tags: [[String]]) -> NostrEvent {
            NostrEvent(id: "", pubkey: "", kind: kind, createdAt: 0, tags: tags, content: "", sig: "")
        }
        #expect(MealPlanEvents.weekId(of: event(kind: 30078, [["client", "x"], ["d", "mealplan-2026-W29"]])) == week)
        #expect(MealPlanEvents.weekId(of: event(kind: 30078, [["d", "grocery-abc"]])) == nil)
        #expect(MealPlanEvents.weekId(of: event(kind: 30078, [["d"]])) == nil)
        #expect(MealPlanEvents.weekId(of: event(kind: 1, [["d", "mealplan-2026-W29"]])) == nil)
    }

    @Test func deletionNamesTheWeekAndTheEvent() async throws {
        let me = try account()
        let event = try await MealPlanEvents.makeDeletion(weekId: week, eventId: "abc", createdAt: 42, keypair: me)
        #expect(event.kind == 5)
        #expect(event.createdAt == 42)
        #expect(event.tags == [["a", "30078:\(me.pubkey):mealplan-2026-W29"], ["k", "30078"], ["e", "abc"]])
        #expect(event.hasValidSignature())
        let withoutId = try await MealPlanEvents.makeDeletion(weekId: week, eventId: nil, createdAt: 42, keypair: me)
        #expect(withoutId.tags.count == 2)
    }
}
