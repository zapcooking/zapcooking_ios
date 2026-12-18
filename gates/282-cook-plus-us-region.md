# GATE — concern/cook-plus-us-region (PR #282: Cook+ features on for the US storefront, with a link to web membership)

Branch cut from origin/main at 1138593 (2.13 bump). One code commit:
- **eefe176**: `CookPlusRegion` (US-storefront gate, fails closed),
  `cheffyEnabled` / `noteReviewEnabled` / `altTextAiEnabled` → `true` behind
  it, `membershipLinkoutEnabled` → `true` as the kill switch for the
  "Get Cook+" link, "Pro Kitchen" → "Cook+", build doc §4.3 rewritten.

**Code frozen at eefe176.** This file is the only commit after it and is the
HEAD commit. A review fix breaks the freeze, so push a fresh gate file last.

Reverses PR #177 **for the US storefront only.** Outside the US the app is
exactly as #177 left it: no Cook+ entry point, copy, price or mention of
buying, **for members as well as non-members** (membership is not an input
to any gate; see Gate 1). Server behaviour, endpoints, the membership check
and `DeleteAccountView` are untouched.

**Next concern:** `feedRelayLoginEnabled` (member NIP-42 login to
`feed.zap.cooking`) stays `false` and out of this PR; it needs the same
`isUSStorefront` check before it is turned on.

## Gate 1: every Cook+ entry point is flag ∧ US storefront
The #177 trace still holds on main (no new entry point since 288fd1a; the
alt-text `aiSection` is now `aiRow`). Each gate now also requires
`CookPlusRegion.shared.isUSStorefront`:
- **Cheffy:** `CheffyGate.entryVisible()` = `cheffyEnabled ∧ US`. It feeds
  both writers of `showCheffy`: the Recipes-tab atom (`MainView.swift:1098`)
  and the feed top bar (`MainView.swift:1426` → `FeedTopBarLayout.controls`).
  `CheffyView(` is built once (`MainView.swift:846`), only under `showCheffy`.
- **Note Review:** `NoteReviewTrigger.isEligible` = `noteReviewEnabled ∧ US ∧
  https image`. It gates `PostCardView.noteReviewEligible`, the only
  condition on both callers of `openNoteReview()` (inline slot, "…" row);
  both `NoteReviewSheet(` sites are reached only from there.
- **Alt-text AI:** `AltTextAiGate.visible()` = `altTextAiEnabled ∧ US`
  replaces the bare flag in `AltTextEditorView.aiRow`. That covers the
  button, the Cook+ capsule and its accessibility label for both hosts
  (note and recipe composers). `generateWithAI()` is called only from that
  button, so its notices are unreachable outside the US.

**Members outside the US:** no gate reads membership; the entries are
hidden before any membership check could run. A member on a non-US
storefront sees no Cheffy atom/button, no Note Review slot/row, and no
"Generate with AI".

**Region read (`wisp/CookPlusRegion.swift`):** `Storefront.current` once
at launch, then `Storefront.updates`. Only `"USA"` is US; no answer yet,
nil, or another code is not. Kept in memory only (each launch starts not-US).
A late US answer turns features on; a move off the US turns them off
mid-session. Skipped in the unit-test host (`XCTestConfigurationFilePath`),
so hosted tests stay not-US and never reach StoreKit.

## Gate 2: the link sits under the four non-member messages only
`CookPlusMembershipLink` renders only when `membershipLinkoutEnabled ∧ US`.
It opens `https://zap.cooking/membership` with `UIApplication.shared.open`,
which goes to Safari. The app has no associated domains, so it can't route
back into the app. No in-app web view, no price.
- (a) `CheffyView.gatedState`, `.notMember`: yes
- (b) Cheffy in-chat `.gated` bubble (`NOT_MEMBER`): yes
- (c) `NoteReviewSheet.membersOnlyContent`: yes
- (d) alt-text `.membersOnly` phase ("Cook+ members feature."): yes
- `.watchOnly` gate, bare-403 `unavailableMessage`, "Sign in … to use
  Cook+.": **no link**.

Copy: `Cheffy.membersOnlyMessage` is now "Cheffy is a Cook+ members
feature." It's shown by (a), (b), (c) and the watch-only gate.
`unavailableMessage` now says "Cook+ membership". "Pro Kitchen" is gone
from the Swift sources.

## Gate 3: user-facing "Cook+" strings
```
grep -rnE 'Cook ?\+|Cook Plus|Pro Kitchen|members? (feature|only)|AI credit|zap\.cooking/membership' --include='*.swift' . \
  | grep -vE '^(\./)?wispTests/' | grep -vE ':[0-9]+:\s*(///|//)'
```
Reachable outside the US: **only `wisp/DeleteAccountView.swift`** (366,
400–413, 631, 686, 689), as before. `CreateGroupSheet.swift:34/36` are
NIP-29 group membership. Everything else (`Cheffy.swift:130/143`,
`AltTextViews.swift:129/259/269/305`, `CookPlusRegion.swift:111/112`) sits
behind a Gate 1 entry point.

## Gate 4: build green; no new warnings in touched files
Mac Studio, Xcode 27.2, iPhone 18 Pro (27.2, `90B23E20-…`), at eefe176:
**TEST BUILD SUCCEEDED**, cold DerivedData. The touched files have no new
warnings. Two files carry warnings that are already on main:
- `wisp/AltTextService.swift`: the comment changed only, and its 6
  isolation warnings are main's.
- `wisp/AltTextViews.swift:323`: main's unchanged
  `service: AltTextService = AltTextService()` default argument.

This commit **removes** main's warnings at `Cheffy.swift` and
`NoteReviewTrigger.swift` (default arguments reading `FeatureFlags`). It
does that by making the four Cook+ Bool flags `nonisolated`.

## Gate 5: full serial suite — same failures as main
```
sh ci_scripts/preboot-sim.sh 90B23E20-BA47-4AD0-98EF-175513626A4B
xcodebuild test-without-building -project wisp.xcodeproj -scheme wisp \
  -destination 'id=90B23E20-BA47-4AD0-98EF-175513626A4B' \
  -derivedDataPath <dd> -parallel-testing-enabled NO \
  -collect-test-diagnostics never -only-testing:wispTests -resultBundlePath <bundle>
sh ci_scripts/gate.sh --parse <bundle>
```
| | passed | failed | skipped | total |
|---|---|---|---|---|
| origin/main 1138593 | 2299 | 7 | 24 | 2330 |
| this branch eefe176 | **2307** | **7** | 24 | **2338** |

+8 = the eight new `CookPlusRegionTests`, all passing. **The failures are
the same seven on both, with the same messages.** Three are the allowed set:
- #4 `FeedRenderableTests/mentionTaggedNoteFollowsReplyGate`
- #117 / #134 `ColorHierarchyTests` ×2

**Four more fail on clean main** and are not this branch's. `gate.sh`
reports them as `NEW` because its `KNOWN_FAILURES` hasn't caught up:
- `SafetyTests`: `notificationDropsReplyInBlockedSubThread`,
  `notificationIngestZapJudgedByResolvedActor`,
  `purgeNonWotQualifiedScrubsInMemoryItems` (they drive
  `NotificationRepository.shared`; the same trio was seen on main f7aa6e2,
  2026-12-05)
- `BlockInstantHideTests/thread_swapsBlockedRepliesForThePlaceholder` (#238)

Strictly, then, this gate **does not meet "only #4/#117/#134"**. It meets
"no failure main doesn't already have". That's Seth's call.

### Test changes
- `CheffyTests.killSwitch_shipsOff_guideline2_1b` →
  `entry_usStorefrontOnly_guideline2_1b`;
  `NoteReviewTriggerTests.killSwitch_shipsOff_guideline2_1b` →
  `eligibility_usStorefrontOnly_guideline2_1b`;
  `AltTextImetaTests.altTextAi_shipsOff_guideline2_1b` →
  `altTextAi_usStorefrontOnly_guideline2_1b`. Each checks: visible on
  US+flag; hidden on non-US+flag, on an unknown storefront (a fresh
  `CookPlusRegion`), and with the flag off.
- New `CookPlusRegionTests`:
  - the country-code mapping
  - unknown, nil and foreign storefronts are not US
  - the three-feature matrix
  - the link appears only with `membershipLinkoutEnabled` ∧ US
  - the link's URL and copy (no price)
  - a late US answer turns the features on
  - `Storefront.updates` US → GBR turns the features and the link off
    mid-session

  The storefront is injected through `watch(current:updates:)`; nothing
  calls StoreKit.
- `ZapGateTests.sellNothingFlagsStayOff` → `creditPurchaseStaysOff` (only
  `noteReviewCreditPurchaseEnabled`). `CheffyTests.bubble_notMemberCode…`
  no longer pins the link-out flag off; it pins Cook+ copy and no Pro
  Kitchen. `bubble_bare403…` now checks the server's
  "available to Cook+ members" string stays out, not the bare word "Cook+".
- Existing gate tests pass `isUSStorefront: true` explicitly, so they
  don't depend on the host's storefront.

## Gate 6: no pbxproj diff (three-dot)
```
git diff --stat origin/main...HEAD -- wisp.xcodeproj/project.pbxproj
```
Empty. The new files are `wisp/CookPlusRegion.swift` and
`wispTests/CookPlusRegionTests.swift` (both synchronized groups). This file
is the only other new one.

## Not done: screenshots
AGENTS.md asks for simulator screenshots of UI changes. This PR has none.
The views that change (the Cheffy gate, the Note Review gate, the alt-text
notice) each own their view model, and no seam can put them into a
not-member state. Capturing them means adding DEBUG seams, which is out of
scope here. Seth's device-pass captures can go under
`docs/screenshots/cook-plus/` instead.

## Gate 7: BY HAND (Seth)
1. **US account with active Cook+** (US storefront). All three features are
   visible:
   - Recipes-tab atom → menu with Cheffy
   - the Cheffy mascot in the feed top bar
   - on a kind-1 note with an https photo, the inline Cheffy slot (≥ 390 pt
     wide) and "Ask Cheffy about this photo" in "…"
   - composer → photo → ALT → "Generate with AI" with the Cook+ capsule, in
     both the note composer and the recipe composer
2. **US non-member.**
   - The Cheffy gate reads "Cheffy is a Cook+ members feature." with one
     **Get Cook+** button. Tap it: **Safari** opens
     `zap.cooking/membership`, not a sheet inside the app.
   - Note Review gate: same copy, Get Cook+, Close.
   - Alt-text "Generate with AI" → "Cook+ members feature." + Get Cook+.
   - No price anywhere.
   - A watch-only account on the Cheffy gate gets the sign-in line and
     **no** button.
3. **Non-US sandbox storefront** (if possible; Settings → App Store →
   Sandbox Account → a non-US region), with a member account. Steps 1–2 show
   **nothing**: no atom menu (Sous Chef opens directly), no top-bar Cheffy,
   no Note Review slot/row, no "Generate with AI". The only Cook+ copy is
   Settings → Account → Delete Account.
