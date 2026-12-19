import Foundation

/// Asking the server to score a recipe that has no Nourish score yet
/// (`POST /api/nourish`). Cook+ only, so it's shown on the US App Store only.
/// Reading scores that already exist is free and is `NourishRepository`'s job.
enum NourishScoringGate {
    @MainActor
    static func visible(
        canSign: Bool,
        flagEnabled: Bool = FeatureFlags.nourishScoringEnabled,
        nourishEnabled: Bool = FeatureFlags.nourishEnabled,
        isUSStorefront: Bool? = nil
    ) -> Bool {
        flagEnabled && nourishEnabled && canSign && (isUSStorefront ?? CookPlusRegion.shared.isUSStorefront)
    }
}

nonisolated enum NourishScoringText {
    static let title = "Nourish"
    static let offer = "See this recipe's Nourish profile across 8 dimensions."
    static let button = "Get Nourish profile"
    static let scoring = "Scoring… (this can take a moment)"
    static let membersOnly = "Nourish scoring is a Cook+ members feature."
    static let retry = "Try again"

    static func problem(_ problem: NourishProblem) -> String {
        switch problem {
        case .unavailable: "Nourish scoring isn't available right now. Try again in a bit."
        case .unsigned: "That didn't go through because it wasn't signed. Try again when you're ready."
        case .failed: "We couldn't score this recipe. Check your connection and try again."
        }
    }

    /// What VoiceOver says when the section changes by itself. Nil = nothing.
    static func announcement(_ step: NourishStep?) -> String? {
        switch step {
        case .scoring: scoring
        case .done(let score): "Nourish profile ready. \(score.overall) out of 10."
        case .membersOnly: membersOnly
        case .problem(let problem): self.problem(problem)
        case .ready, .checking, .askingConsent, nil: nil
        }
    }
}

nonisolated enum NourishProblem: Equatable, Sendable {
    /// The server or the membership check is down. Also a 403 we couldn't confirm.
    case unavailable
    case unsigned
    case failed
}

/// What the recipe page shows where the score card goes.
nonisolated enum NourishStep: Equatable, Sendable {
    case ready
    /// Deciding whether to ask for AI consent. Nothing has been sent.
    case checking
    case askingConsent
    case scoring
    case done(NourishScore)
    case membersOnly
    case problem(NourishProblem)

    /// Nil shows nothing, as before scoring existed. The button needs pantry to have
    /// answered that there's no score: no answer isn't the same as none.
    static func shown(
        _ current: NourishStep?, pantryHasNoScore: Bool, hasIngredients: Bool, visible: Bool
    ) -> NourishStep? {
        guard visible, hasIngredients else { return nil }
        return current ?? (pantryHasNoScore ? .ready : nil)
    }
}

/// The body of `POST /api/nourish`. No pubkey of the person asking: the signature
/// says who it is.
///
/// The server only publishes the score when the author, d-tag and content hash are
/// all there, so the recipe is sent exactly as it was published: not scaled, and the
/// hash without any trimming.
nonisolated struct NourishScoreRequest: Encodable, Equatable, Sendable {
    let eventId: String
    let title: String
    let ingredients: [String]
    let servings: String
    let tags: [String]
    let recipePubkey: String
    let recipeDTag: String
    let contentHash: String

    /// Nil when there are no ingredients, which the server refuses.
    init?(_ event: NostrEvent) {
        let recipe = RecipeParser.parse(event)
        guard !recipe.content.ingredients.isEmpty else { return nil }
        let title = recipe.title?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        eventId = event.id
        self.title = title.isEmpty ? recipe.dTag : title
        ingredients = recipe.content.ingredients
        servings = recipe.content.details.servings ?? ""
        tags = recipe.hashtags
        recipePubkey = event.pubkey
        recipeDTag = recipe.dTag
        contentHash = Nip98.sha256Hex(Data(event.content.utf8))
    }
}

nonisolated enum NourishScoreReply: Equatable, Sendable {
    case scored(NourishScore)
    /// A 403. The server sends it for non-members and also when its own membership
    /// lookup fails, so it proves nothing until the signed check agrees.
    case forbidden
    case problem(NourishProblem)
    /// The account changed before anything was sent.
    case accountChanged
}

/// Contract read from `src/routes/api/nourish/+server.ts` and `membershipCheck.ts`
/// on `zapcooking/frontend` main, 2026-12-19. Errors are `{ success: false, error }`
/// with no `code`.
struct NourishScoreService {
    var client: URLSession = HttpClientFactory.computeClient

    static let path = "api/nourish"

    func score(_ request: NourishScoreRequest, signer: Nip98Signing) async -> NourishScoreReply {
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
        } catch is ZapCookingApiError {
            return .problem(.failed)
        } catch {
            // Only signing throws anything else: the signer app refused or didn't answer.
            return .problem(.unsigned)
        }
    }

    nonisolated static func map(status: Int, body: Data) -> NourishScoreReply {
        let json = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
        switch status {
        case 200..<300:
            guard let json, json["success"] as? Bool == true, let score = parse(json) else { return .problem(.failed) }
            return .scored(score)
        case 401: return .problem(.unsigned)
        case 403: return .forbidden
        case 503: return .problem(.unavailable)
        default:
            // "Unable to verify membership at this time" comes as a plain 500.
            let reason = [json?["code"], json?["error"]].compactMap { $0 as? String }.joined(separator: " ")
            return .problem(reason.localizedCaseInsensitiveContains("membership") ? .unavailable : .failed)
        }
    }

    /// `parseScores` reads a missing dimension as 0. With none of them there, that
    /// would be a card of zeros, so it's a failure instead.
    private nonisolated static func parse(_ json: [String: Any]) -> NourishScore? {
        guard let scores = json["scores"] as? [String: Any],
              NourishParser.dimensions.contains(where: { (scores[$0.key] as? [String: Any])?["score"] is NSNumber }),
              var score = NourishParser.parseScores(scores, improvements: NourishParser.extractImprovements(json))
        else { return nil }
        score.macros = NourishParser.parseMacros(json["macros"])
        return score
    }
}

/// Signs only while the account that asked is still the active one, checked before
/// and after signing: a signer app can take a while.
nonisolated struct ActiveAccountSigner: Nip98Signing {
    struct AccountChanged: Error {}

    let delegate: any Nip98Signing
    let isActive: @MainActor @Sendable () -> Bool

    var pubkeyHex: String { delegate.pubkeyHex }

    func signEvent(kind: Int, content: String, tags: [[String]]) async throws -> NostrEvent {
        guard await isActive() else { throw AccountChanged() }
        let event = try await delegate.signEvent(kind: kind, content: content, tags: tags)
        guard await isActive() else { throw AccountChanged() }
        return event
    }
}
