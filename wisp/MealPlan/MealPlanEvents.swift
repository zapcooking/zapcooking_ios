import Foundation

/// The meal-plan event: kind 30078, d-tag `mealplan-{weekId}`, payload NIP-44
/// encrypted to the user's own key. Port of Android `mealplan/MealPlanEvents.kt`
/// and web `plannerService.ts`.
nonisolated enum MealPlanEvents {

    static let kind = 30078
    static let deletionContent = "Deleted meal plan"

    enum EventError: Error, Equatable {
        /// The plan was made by a newer app and must not be written back.
        case readOnly
        case invalidWeek
    }

    /// `d` and `client`, and nothing else. A plaintext recipe tag next to a dated
    /// d-tag would show relays what the user is cooking and when. The contract
    /// fixes this set, so the "client tag" setting doesn't apply here.
    static func tags(for weekId: String) -> [[String]] {
        [["d", MealPlanWeek.dTag(for: weekId)], ["client", "Zap Cooking"]]
    }

    static func weekId(of event: NostrEvent) -> String? {
        guard event.kind == kind,
              let dTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] else { return nil }
        return MealPlanWeek.weekId(fromDTag: dTag)
    }

    /// Encrypt and sign `plan`, dated `plan.updatedAt`; call
    /// `PlannerMutations.stampForPublish` first. Signs as `keypair`, whichever
    /// account is active by then.
    static func make(_ plan: MealPlan, keypair: Keypair) async throws -> NostrEvent {
        guard !plan.isReadOnly else { throw EventError.readOnly }
        guard MealPlanWeek.isValid(plan.week) else { throw EventError.invalidWeek }
        let content = try await Signer.nip44Encrypt(
            keypair: keypair, peerPubkey: keypair.pubkey, plaintext: MealPlanSchema.serialize(plan)
        )
        return try await Signer.sign(
            keypair: keypair, kind: kind, tags: tags(for: plan.week), content: content, createdAt: plan.updatedAt
        )
    }

    /// Decrypt and read one event. Anything that goes wrong is `.decryptFailed`,
    /// never an empty week; only cancellation throws.
    static func decrypt(_ event: NostrEvent, weekId: String, keypair: Keypair) async throws -> MealPlanPayloadResult {
        guard !event.content.isEmpty else { return .decryptFailed("Event missing content") }
        guard event.pubkey == keypair.pubkey else { return .decryptFailed("Event is from another account") }
        do {
            let plaintext = try await Signer.nip44Decrypt(
                keypair: keypair, peerPubkey: keypair.pubkey, payload: event.content
            )
            return MealPlanSchema.parse(plaintext, weekId: weekId)
        } catch let error as CancellationError {
            throw error
        } catch {
            return .decryptFailed(String(describing: error))
        }
    }

    /// NIP-09 deletion of a week. `createdAt` must be at least the week's last
    /// `created_at`, or relays keep the newest version.
    static func makeDeletion(weekId: String, eventId: String?, createdAt: Int, keypair: Keypair) async throws -> NostrEvent {
        guard MealPlanWeek.isValid(weekId) else { throw EventError.invalidWeek }
        var tags = Nip09.deletionTagsForAddressable(
            kind: kind, pubkey: keypair.pubkey, dTag: MealPlanWeek.dTag(for: weekId)
        )
        if let eventId { tags.append(["e", eventId]) }
        return try await Signer.sign(
            keypair: keypair, kind: Nip09.kindDeletion, tags: tags, content: deletionContent, createdAt: createdAt
        )
    }
}
