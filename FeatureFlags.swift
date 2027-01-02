import Foundation

/// Compile-time feature kill switches for App Store compliance (build spec
/// §4.2 / §4.3, Gate 0-F).
///
/// iOS-specific posture: the app sells nothing in the app, and links to web
/// membership on the US storefront only (build spec §4.3). The Cook+
/// features (Cheffy, Note Review, alt-text AI) are each gated on their flag
/// AND `CookPlusRegion.shared.isUSStorefront`, which fails closed: an
/// unknown, nil or not-yet-answered storefront counts as not-US. Outside
/// the US there is no Cook+ entry point, copy, price or link, for members
/// too. On the US storefront a non-member's "Cook+ members feature" message
/// carries one "Get Cook+" button to `zap.cooking/membership` in Safari; no
/// price, no in-app checkout. These flags mirror Android's `MEMBERSHIP_LINKOUT_ENABLED` / `FeatureFlags` pattern:
/// each is a compile-time constant, so a review-driven change is a flag flip
/// and a resubmit, not a refactor. Flip a value here only — never branch the
/// behavior at call sites with a local literal.
enum FeatureFlags {
    /// Zaps on posts (NIP-57 tip affordance on feed posts / recipes).
    ///
    /// In 2023 Apple forced Damus to remove post-level zaps (Guideline 3.1.1),
    /// treating tips tied to digital content as IAP-requiring; profile-level
    /// zaps were allowed. Primal ships post-level zaps on iOS today, so the
    /// landscape has eased — but that is precedent-by-observation, not a
    /// written rule change, and review is uneven. Ship `true`; when `false`,
    /// every post-level zap affordance is removed (kind-1 card bolt and
    /// quick zap, zap-poll vote rows, article / recipe bar bolt, live-stream
    /// host and chat zaps) and only the profile-level zap on `ProfileView`
    /// remains. Views consult `ZapGate`, never this constant directly; the
    /// truth table is `ZapGateTests`. If review pushes back, flip to `false`
    /// and resubmit.
    static let zapsOnPosts: Bool = true

    /// The "Get Cook+" link to `zap.cooking/membership` under a non-member
    /// message (`CookPlusMembershipLink`), US storefront only. Outside the US,
    /// external-link UI for digital goods generally requires the StoreKit
    /// External Purchase Link Entitlement, so the link is also gated on
    /// `CookPlusRegion` and never shows there. The US rules for external
    /// links are still being decided in court (Epic v. Apple, before the
    /// Supreme Court since June 2026), so this flag is the kill switch: flip
    /// it to `false` and resubmit, and every non-member message goes back to
    /// message-only while the Cook+ features stay as they are.
    nonisolated static let membershipLinkoutEnabled: Bool = true

    /// Fresh, the curated feed from `wss://feed.zap.cooking` (build spec §2
    /// "Fresh feed relay"), as an entry in the feed picker. Operational, not
    /// a compliance switch: Fresh is free tier only and never logs in. While
    /// `false` the picker has no Fresh entry and a stored `FRESH` landing
    /// falls back to OnlyFood. On: Fresh leads the picker and is the landing
    /// feed for accounts that sign in after this build
    /// (`FeedDefaultMigration`); accounts already on the device keep theirs.
    static let freshFeedEnabled: Bool = true

    /// Fresh's special cards: "From the recipe box" and topic spotlights
    /// woven into the Fresh list (web `freshFeed/specials*`). Operational,
    /// free tier only: no memory cards, no membership copy, no login. While
    /// `false` nothing places a card, fetches the topic list or asks for a
    /// topic preview, and the Fresh list is exactly as before.
    /// Nonisolated: the topic list (an actor) reads it.
    nonisolated static let freshSpecialsEnabled: Bool = true

    /// Sous Chef URL import (Concern 2.5) — free anonymous
    /// `/api/extract-recipe/public` extraction into a preview + publish
    /// flow. Nothing on the URL path is gated or sold, so this is a plain
    /// operational kill switch, not a compliance one: when `false`, the
    /// Recipes-tab entry point disappears (`SousChefGate.entryVisible`)
    /// and no Sous Chef surface is reachable.
    static let sousChefImportEnabled: Bool = true

    /// Nourish read (Concern 3.5) — pantry kind-30078 Explore + recipe-detail
    /// card. Operational kill switch, not a compliance one: when `false`, the
    /// My Kitchen Nourish tab and the detail card disappear. Compute
    /// (`POST /api/nourish`) has its own flag, `nourishScoringEnabled`.
    nonisolated static let nourishEnabled: Bool = true

    /// Nourish scoring: a button on a recipe with no score that asks the server for
    /// one (`POST /api/nourish`, NIP-98, Cook+ members). **US storefront only**, same
    /// reason and the same region gate as `cheffyEnabled` (`NourishScoringGate`).
    /// Off until Seth approves the new AI consent text, which turning this on also
    /// turns on: everyone who already agreed is asked once more (`AiConsent`).
    nonisolated static let nourishScoringEnabled: Bool = false

    /// Plan with Cheffy: a button in the planner that asks the server for a week of
    /// meals (`POST /api/zappy/meal-plan`, NIP-98, Cook+ members). Needs
    /// `mealPlannerEnabled` too. Same rules as `nourishScoringEnabled`. Before it's
    /// turned on, Seth also approves the allergy warning, and one real plan has to be
    /// checked on web and Android.
    nonisolated static let cheffyMealPlanEnabled: Bool = false

    /// Recipe packs: a "Recipes | Packs" switch on the Recipes tab, with Discover,
    /// Mine and Saved. Read-only and free. While `false` there's no switch, no pack
    /// request, and the Recipes tab is as it was.
    static let recipePacksEnabled: Bool = false

    /// Meal planner (My Kitchen › Planner): a week of meals, encrypted to the
    /// cook and shared with web and Android. Operational, not a compliance
    /// switch: free, nothing sold. While `false` there's no tab, no planner
    /// request and nothing stored on the device. Before it's turned on, the new
    /// wording in `PlannerText` needs Seth's approval, and a week has to be
    /// checked by hand across web, iOS and Android.
    nonisolated static let mealPlannerEnabled: Bool = false

    /// Recipe comments: the thread under a recipe (kind 1111, as on zap.cooking), and
    /// replies to a recipe going out as such a comment instead of a kind 1 note. One
    /// switch for both, so no version sends comments it can't show. While `false` the
    /// recipe screen, its requests and what the app publishes are as they were. Turning
    /// it on needs Seth's approval.
    nonisolated static let recipeCommentsEnabled: Bool = false

    /// Saving a private reply as a draft on relays. Off until both apps keep the Private switch
    /// of a draft (`private_reply`). While `false` the composer says so and stays open. A draft
    /// that has the switch still opens with it on.
    nonisolated static let privateReplyDraftsEnabled: Bool = false

    /// Grocery lists (My Kitchen › Grocery): encrypted to the cook and shared with web
    /// and Android. Operational, not a compliance switch: free, nothing sold. While
    /// `false` there's no grocery request and nothing stored on the device. It stays
    /// off until unsaved changes are kept on the phone, Seth has approved the new
    /// wording, and a list has been checked by hand across web, iOS and Android.
    static let groceryListsEnabled: Bool = false

    /// Cheffy chat (Concern C-E) — member-gated `POST /api/zappy` behind
    /// NIP-98. **US storefront only (Guideline 2.1(b) / 3.1.3(b))**: App
    /// Review's inquiry of 2026-10-26 asked which paid features the app
    /// unlocks without IAP; Cook+ is sold off-app, so outside the US the
    /// answer has to be "none". `CheffyGate.entryVisible` is this flag AND
    /// `CookPlusRegion.shared.isUSStorefront` — never consult the flag alone.
    /// Turning the region half off re-opens 2.1(b). When the gate is closed
    /// (flag off, or not the US storefront), both entries disappear — the
    /// Recipes-tab Intelligence atom and the feed top bar's Cheffy button —
    /// and no Cheffy surface is reachable.
    nonisolated static let cheffyEnabled: Bool = true

    /// Cheffy Note Review (Concern: note review) — member-gated
    /// `POST /api/zappy/note-review` behind NIP-98, drafting a reply to a
    /// photo in a kind-1 note. **US storefront only**, same reason and the
    /// same region gate as `cheffyEnabled`. When `NoteReviewTrigger.isEligible`
    /// is closed (flag off, or not the US storefront), the card's menu entry
    /// and inline slot disappear and no Note Review surface is reachable.
    nonisolated static let noteReviewEnabled: Bool = true

    /// Alt-text AI generation — member-gated `POST /api/zappy/ask-photo`
    /// with `purpose: "alt"` behind NIP-98, filling the composer's alt-text
    /// editor with a draft description. **US storefront only**, same reason
    /// and the same region gate as `cheffyEnabled` (`AltTextAiGate.visible`).
    /// When the gate is closed, the "Generate with AI" action (and its Cook+
    /// label) disappears from the editor and manual entry remains.
    nonisolated static let altTextAiEnabled: Bool = true

    /// Member login (NIP-42) to the curated feed relay,
    /// `wss://feed.zap.cooking`. **`false` on iOS (Guideline 2.1(b))**, same
    /// reason as `cheffyEnabled`: the relay serves everyone the last 14 days,
    /// and a logged-in Cook+ member the full history, full topic feeds and
    /// the archive views. Those are paid unlocks sold off-app, so iOS must
    /// not reach them. Logging in is also the only thing that tells that
    /// relay who is reading. REVERSIBLE on the same condition as the other
    /// Cook+ flags (a region-gated external purchase link). When `false`,
    /// `Nip42.buildAuthEvent` refuses to sign a challenge for that host, so
    /// no relay path in the app (the shared pool, the group pool, Lazarus)
    /// can answer its AUTH. Consulted through `Nip42.loginAllowed`, never
    /// directly. `nonisolated` because the signing paths run off the main
    /// actor.
    nonisolated static let feedRelayLoginEnabled: Bool = false

    /// Lightning credit purchase for Note Review (21-sat pay-per-use LLM).
    /// **Hard `false` on iOS, and the purchase code path is intentionally NOT
    /// ported.** Paying Lightning in-app to unlock an in-app AI feature is the
    /// single clearest 3.1.1 violation in the Android codebase (build spec
    /// §4.3). This flag exists so any future port can be gated from one place
    /// rather than threaded through every call site.
    static let noteReviewCreditPurchaseEnabled: Bool = false

    /// Bites, the short cooking videos. On since 2.17 (2), with Seth's yes. While `false` there's
    /// no drawer row, so nothing opens the screen, and nothing is asked of a relay or the website
    /// for it.
    nonisolated static let bitesEnabled: Bool = true
}
