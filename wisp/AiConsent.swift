import Foundation

/// AI data-sharing consent (App Review Guideline 5.1.2(i)): the Cook+ AI
/// features (Cheffy chat, Note Review, AI alt text, Nourish scoring, Plan with Cheffy) send the member's
/// content to OpenAI through zap.cooking, so the app asks once, before
/// the first request that would reach OpenAI, and sends nothing until
/// the member taps Allow.
///
/// One consent covers all of them. It is stored per account (the
/// key ends in `_<pubkey>`, so account deletion's `sweepDefaults` removes
/// it with the rest of the account's defaults) as the consent version the
/// member agreed to. A higher `currentVersion` asks everyone again.
/// Withdrawing (Settings → Account → Privacy) removes the key, so the next
/// AI request asks again.
///
/// Sous Chef URL import is deliberately out of scope: it sends one public
/// web address, anonymously, with no public key.
nonisolated enum AiConsent {
    /// What the person agrees to. A change in substance (a new provider, new data
    /// sent) needs a new version, and everyone is asked again.
    struct Wording: Equatable, Sendable {
        let version: Int
        let body: String
        let settingsExplainer: String
    }

    /// Nourish scoring and Plan with Cheffy send new data: a recipe, and a set of
    /// recipes with week preferences. The new wording waits for one of them, so
    /// nobody is asked again about a feature they can't see.
    static func wording(nourishScoring: Bool, mealPlan: Bool) -> Wording {
        nourishScoring || mealPlan ? withRecipes : original
    }

    static var current: Wording {
        wording(
            nourishScoring: FeatureFlags.nourishScoringEnabled,
            mealPlan: FeatureFlags.cheffyMealPlanEnabled
        )
    }

    static var currentVersion: Int { current.version }

    private static let original = Wording(
        version: 1,
        body: "To help, Zap Cooking sends what you give Cheffy (your message, a photo you're describing, or the note you ask it to review) to OpenAI through our server. Your public key is attached so we can check your Cook+ membership. OpenAI says it deletes this data after 30 days. Nothing is sent unless you allow it.",
        settingsExplainer: "Cheffy, Note Review and AI descriptions send your content to OpenAI only after you allow it. Withdraw and Cheffy asks again next time."
    )

    private static let withRecipes = Wording(
        version: 2,
        body: "To help, Zap Cooking sends what Cheffy needs (your message, a photo you're describing, a note you ask it to review, a recipe you ask it to score, or the recipes and preferences it plans your week with) to OpenAI through our server. Your public key is attached so we can check your Cook+ membership. OpenAI says it deletes this data after 30 days. Nothing is sent unless you allow it.",
        settingsExplainer: "Cheffy, Note Review, AI descriptions, Nourish scoring and meal planning send your content to OpenAI only after you allow it. Withdraw and Cheffy asks again next time."
    )

    static func key(pubkey: String) -> String { "ai_consent_version_\(pubkey)" }

    // MARK: Copy

    static let title = "Cheffy uses AI"
    static var body: String { current.body }
    static let allowTitle = "Allow"
    static let declineTitle = "Not now"
    static let privacyPolicyTitle = "Privacy Policy"
    static let privacyPolicyURL = URL(string: "https://zap.cooking/privacy")!

    // MARK: Settings copy

    static let settingsSectionTitle = "Privacy"
    static let settingsRowTitle = "AI data sharing"
    static let settingsAllowed = "Allowed"
    static let settingsNotAllowed = "Not allowed"
    static let settingsWithdrawTitle = "Withdraw"
    static var settingsExplainer: String { current.settingsExplainer }

    // MARK: Preflight for features that don't know membership at the tap

    /// What a tap on Note Review / AI alt text does before anything reaches
    /// an AI endpoint.
    enum Preflight: Equatable, Sendable {
        /// Consent is stored: send as today; the server decides membership.
        case send
        /// Member, or membership could not be read: show the consent step.
        case ask
        /// A verified non-member: show the members-only message, send
        /// nothing, and never show the consent step.
        case notMember
    }

    /// Pure mapping for an account with no stored consent. `status` is nil
    /// when the owner check failed: the request might reach OpenAI, so ask.
    static func preflight(forMembership status: MembershipStatus?) -> Preflight {
        guard let status else { return .ask }
        if status.owner && !status.isActive { return .notMember }
        return .ask
    }
}

/// Per-account consent storage. Injectable (`defaults`, `version`) so tests
/// use their own suite and can simulate a version bump.
nonisolated struct AiConsentStore: @unchecked Sendable {
    var defaults: UserDefaults = .standard
    var version: Int = AiConsent.currentVersion

    /// True when this account agreed to the current consent version (or a
    /// later one).
    func isGranted(pubkey: String) -> Bool {
        defaults.integer(forKey: AiConsent.key(pubkey: pubkey)) >= version
    }

    /// True when any consent is stored for this account, even an older
    /// version: the Settings row stays visible so it can be withdrawn.
    func hasStoredConsent(pubkey: String) -> Bool {
        defaults.integer(forKey: AiConsent.key(pubkey: pubkey)) > 0
    }

    func grant(pubkey: String) {
        defaults.set(version, forKey: AiConsent.key(pubkey: pubkey))
    }

    func withdraw(pubkey: String) {
        defaults.removeObject(forKey: AiConsent.key(pubkey: pubkey))
    }

    /// The full preflight for a member-gated AI tap: stored consent sends;
    /// otherwise run the NIP-98 owner check (it never reaches OpenAI) and
    /// map it. Anything but a verified non-member asks.
    func preflight(
        pubkey: String,
        readMembership: () async throws -> MembershipStatus
    ) async -> AiConsent.Preflight {
        if isGranted(pubkey: pubkey) { return .send }
        let status = try? await readMembership()
        return AiConsent.preflight(forMembership: status)
    }
}
