import Foundation

/// Encrypting, decrypting and signing as one account, replaceable in tests.
nonisolated struct MealPlanCrypto {
    /// The signer app refused, timed out or wasn't reachable. The record itself may
    /// be fine, so this is never read as a broken one.
    struct SignerRefused: Error {}

    var encrypt: (Keypair, String) async throws -> String
    var decrypt: (Keypair, String) async throws -> String
    var sign: (_ keypair: Keypair, _ tags: [[String]], _ content: String, _ createdAt: Int) async throws -> NostrEvent

    static let signer = MealPlanCrypto(
        encrypt: { keypair, plaintext in
            try await Signer.nip44Encrypt(keypair: keypair, peerPubkey: keypair.pubkey, plaintext: plaintext)
        },
        decrypt: { keypair, payload in
            do {
                return try await Signer.nip44Decrypt(keypair: keypair, peerPubkey: keypair.pubkey, payload: payload)
            } catch Signer.SignerError.malformedPayload {
                throw Signer.SignerError.malformedPayload
            } catch {
                throw keypair.isRemote ? SignerRefused() : error
            }
        },
        sign: { keypair, tags, content, createdAt in
            try await Signer.sign(
                keypair: keypair, kind: MealPlanEvents.kind, tags: tags, content: content, createdAt: createdAt
            )
        }
    )
}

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
    ///
    /// `check` runs before encrypting, before signing and before returning, since a
    /// signer app can take seconds. It throws to stop.
    static func make(_ plan: MealPlan, keypair: Keypair, crypto: MealPlanCrypto = .signer,
                     check: () throws -> Void = {}) async throws -> NostrEvent {
        guard !plan.isReadOnly else { throw EventError.readOnly }
        guard MealPlanWeek.isValid(plan.week) else { throw EventError.invalidWeek }
        try check()
        let content = try await crypto.encrypt(keypair, MealPlanSchema.serialize(plan))
        try check()
        let event = try await crypto.sign(keypair, tags(for: plan.week), content, plan.updatedAt)
        try check()
        return event
    }

    /// Decrypt and read one event. A record that can't be read is `.decryptFailed`,
    /// never an empty week. Throws only for cancellation and `SignerRefused`.
    static func open(_ event: NostrEvent, weekId: String, keypair: Keypair,
                     crypto: MealPlanCrypto = .signer) async throws -> MealPlanPayloadResult {
        guard !event.content.isEmpty else { return .decryptFailed("Event missing content") }
        guard event.pubkey == keypair.pubkey else { return .decryptFailed("Event is from another account") }
        do {
            return MealPlanSchema.parse(try await crypto.decrypt(keypair, event.content), weekId: weekId)
        } catch let error as CancellationError {
            throw error
        } catch let error as MealPlanCrypto.SignerRefused {
            throw error
        } catch {
            return .decryptFailed(String(describing: error))
        }
    }

    /// Like `open`, with a signer's refusal as `.decryptFailed` too.
    static func decrypt(_ event: NostrEvent, weekId: String, keypair: Keypair) async throws -> MealPlanPayloadResult {
        do {
            return try await open(event, weekId: weekId, keypair: keypair)
        } catch is MealPlanCrypto.SignerRefused {
            return .decryptFailed("The signer didn't unlock it")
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
