import Foundation

/// Why Cheffy couldn't make a plan.
nonisolated enum CheffyPlanProblem: Equatable, Sendable {
    /// A membership error, or a 403 we couldn't confirm.
    case unavailable
    case busy
    case unsigned
    /// The answer was rejected, by the server or by `MealPlanGeneration.check`, or the
    /// server failed.
    case noPlan
    case offline
    case timedOut
    /// Recipes loaded, but none of them fit these meals.
    case noneFit([MealSlotKey])
    case recipesNotLoaded
}

nonisolated enum MealPlanReply: Equatable, Sendable {
    /// Not checked yet.
    case plan([MealPlanGeneration.Suggestion])
    /// A 403. It proves nothing until the signed check agrees.
    case forbidden
    case problem(CheffyPlanProblem)
    /// The server looked at the recipes and found none that fit.
    case noneFit
    /// The account changed before anything was sent.
    case accountChanged
}

/// `POST /api/zappy/meal-plan`. Contract read from
/// `src/routes/api/zappy/meal-plan/+server.ts` on `zapcooking/frontend` main,
/// 2026-12-23. Errors are `{ ok: false, error, code? }`, and their text is never shown.
struct MealPlanService {
    var client: URLSession = HttpClientFactory.computeClient

    static let path = "api/zappy/meal-plan"

    func plan(_ request: MealPlanGeneration.Request, signer: Nip98Signing) async -> MealPlanReply {
        do {
            let (response, data) = try await ZapCookingApi.authedPost(
                signer: signer,
                path: Self.path,
                body: ZapCookingApi.encodeJSON(request),
                client: client,
                isUnauthorized: { http, _ in http.statusCode == 401 }
            )
            return Self.map(status: response.statusCode, body: data)
        } catch is ActiveAccountSigner.AccountChanged {
            return .accountChanged
        } catch ZapCookingApiError.notSignedIn {
            return .problem(.unsigned)
        } catch ZapCookingApiError.transport(let message) {
            return .problem(message == ZapCookingApi.timedOutTransportMessage ? .timedOut : .offline)
        } catch is ZapCookingApiError {
            return .problem(.noPlan)
        } catch {
            // Only signing throws anything else: the signer app refused or didn't answer.
            return .problem(.unsigned)
        }
    }

    nonisolated static func map(status: Int, body: Data) -> MealPlanReply {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        let code = json?["code"] as? String
        switch status {
        case 200..<300:
            guard let json, json["ok"] as? Bool == true, let plan = json["plan"] as? [String: Any],
                  let meals = plan["meals"] as? [[String: Any]] else { return .problem(.noPlan) }
            // Whatever is missing fails the check.
            return .plan(meals.map { meal in
                MealPlanGeneration.Suggestion(
                    day: meal["day"] as? String ?? "", slot: meal["slot"] as? String ?? "",
                    a: meal["a"] as? String ?? "", reason: meal["reason"] as? String
                )
            })
        case 401: return .problem(.unsigned)
        case 403: return .forbidden
        case 429: return .problem(.busy)
        default:
            if code == "no-candidates" { return .noneFit }
            // A 503: the server couldn't count this request, so it didn't ask Cheffy.
            if code == "TRY_AGAIN" { return .problem(.unavailable) }
            let reason = [code, json?["error"] as? String].compactMap { $0 }.joined(separator: " ")
            return .problem(reason.localizedCaseInsensitiveContains("membership") ? .unavailable : .noPlan)
        }
    }
}

/// Says when the signer is being asked, which can take a while with a signer app. A
/// signature that's still valid is used again, so it isn't always asked.
nonisolated struct ObservedSigner: Nip98Signing {
    let delegate: any Nip98Signing
    let onSigning: @MainActor @Sendable (Bool) -> Void

    var pubkeyHex: String { delegate.pubkeyHex }

    func signEvent(kind: Int, content: String, tags: [[String]]) async throws -> NostrEvent {
        await onSigning(true)
        do {
            let event = try await delegate.signEvent(kind: kind, content: content, tags: tags)
            await onSigning(false)
            return event
        } catch {
            await onSigning(false)
            throw error
        }
    }
}
