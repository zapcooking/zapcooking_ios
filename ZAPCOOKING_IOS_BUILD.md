# Zap Cooking — iOS Build Spec

Single running doc that owns the adaptation of the `zapcooking/zapcooking_ios`
Wisp fork into the **Zap Cooking** iOS app. Same role as
`ZAPCOOKING_ANDROID_BUILD.md` in the Android repo: agents read this first,
execute **one concern per PR**, stop at gates for confirmation, and keep this
doc current as state evolves.

**Premise:** the fork already ships a production-grade SwiftUI Nostr client
(~86.6k LOC): Spark wallet, NIP-57 zaps, NIP-17 DMs, NIP-65 outbox routing,
NIP-42 relay AUTH, NIP-23 article rendering, encrypted drafts, scheduled posts,
on-device LightGBM spam filter, ObjectBox cache, Apple key recovery (iCloud Keychain).
Zap Cooking is a food-first layer on top. We do **not** rebuild Nostr plumbing
and we do **not** port all 40+ web routes.

**Backend-as-API rule:** AI and membership are server-side on `zap.cooking`.
The app NEVER holds OpenAI/Strike/Stripe keys. It calls HTTPS endpoints; it
does not reimplement them in Swift.

**Android-is-the-reference rule:** where a feature exists on Android, the
Android implementation is the spec — including its bug fixes. Port behavior,
not just shape. §7 lists the fixes that were paid for once and must not be
re-earned.

> Verified against `zapcooking/zapcooking_ios` @ `d51f260` and
> `zapcooking/zap_cooking_android` @ `4389530` (v1.3.6) on 2026-08-04.
> Where this doc and the fork's `AGENTS.md`/`README.md` disagree, this doc
> wins — those still describe upstream Wisp.

---

## 0. Fork state — verified, not assumed

The iOS repo is an **untouched fork**. Nothing has been done yet. Specifically:

| Check | State |
|---|---|
| Zap Cooking commits | **Zero.** Latest commit is upstream `barrydeen/wisp` PR #425 |
| `zapcooking` string in Swift source | **2 matches**, both incidental (a spec doc + a comment) |
| Bundle identifier | `cooking.zap.app` (Concern 0.1; ShareExtension `cooking.zap.app.ShareExtension`) |
| Development team | `Z26TJQZZWC` (Concern 0.1) |
| Product name / README | "Wisp" throughout |
| `relay.wisp.talk` / `chat.wisp.talk` | **Removed** (Concern B) — default group relay is `wss://pantry.zap.cooking`; share URLs are `zap.cooking` shapes |
| `relay.damus.io` | **35 Swift files** — and that relay **shut down end of July 2026** |
| Deployment target | iOS **18.0** (Gate 0-C answered; macOS/visionOS targets unchanged) |
| NIP-98 | **Present** (Concern 0.6) — `Nip98.swift` + `Nip98HeaderCache.swift` |
| NIP-22 | **Absent** — no comments |
| Recipe / food domain | **Absent entirely** |

Two of those are live breakage, not cosmetics: **damus is a dead relay in 41
files**, and **the app phones home to Barry's relay infrastructure**. Both are
Phase 0, before any feature work.

### Build commands (headless / CI)

Open `wisp.xcodeproj` in Xcode, or use `xcodebuild`. On Sequoia the eligible
simulator SDK is currently **26.2** (Xcode **26.3** ceiling).

```
xcodebuild -project wisp.xcodeproj -scheme wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.2' \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES build
```

**Gate box (MacinCloud, Xcode 26.6, iOS 26.5 runtime only).** `~/gate.sh
<branch>` is `ci_scripts/gate.sh` (versioned; `cp` it over after a change).
Every GATE.md block for the box must copy its invocation exactly:

```
xcodebuild test -project wisp.xcodeproj -scheme wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17 Pro,OS=26.5' \
  -skipPackagePluginValidation \
  -parallel-testing-enabled NO \
  -only-testing:wispTests<or /Suite> test
```

Do **not** add `CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES` on the box: they
invalidate the cached `breez_sdk_sparkFFI` .pcm and the build fails with a
stale-module error (C-E, 2026-09-02). `OS=26.2` is the Air form and does not
exist there. The pbxproj guard is the three-dot `origin/main...HEAD` diff.

**Freeze rule (C-J, 2026-09-03).** `GATE.md` must be the **last commit** on
the branch when the gate runs, and its hash is what the merge check refers
to. **Review fixes are code and re-open the freeze**: after any commit that
follows the gate file — Copilot findings included — push a fresh `GATE.md`
pinning the new HEAD and rerun. `gate.sh` refuses to run when `GATE.md` is
not the HEAD commit. #47/#48 shipped a crash through exactly that gap.

**Verdict source (C-J, 2026-09-03).** `gate.sh` judges the `.xcresult`
bundle via `xcresulttool get test-results summary`, not xcodebuild's text.
The suite is Swift Testing; the `Executed N tests` lines are the empty
XCTest portion and read 0/0/0 while the real suite runs. A **zero total is
a failed gate**, and any failure outside the known set (#57) fails it.
`~/gate.sh --parse <bundle>` re-judges an existing bundle.

`-skipPackagePluginValidation` is required for headless/`xcodebuild` and CI:
`swift-secp256k1` ships a `SharedSourcesPlugin` that fails SwiftPM plugin
validation outside Xcode's interactive trust prompt. Xcode GUI builds that
have already accepted the plugin do not need the flag.

**Test baseline (post Concern 2.4, on 4.1).** Three numbers, do not mix them:

| Number | What it is |
|---|---|
| **530/1** | Hermetic `wispTests` (`-only-testing:wispTests`). 530 pass, 1 fail (`#4` `FeedRenderableTests.mentionTaggedNoteFollowsReplyGate`). This is the gate number. |
| **531/1** | Same suite with one live round-trip **enabled and green**. Opt-in; not the default. |
| **536** | `@Test` annotations on disk. Includes the five skipped live tests (NIP-98, recipe-publish, recipe-compose, saved-list, NIP-56). Not a pass count. |

The five live network tests are opt-in and **skipped** in the default run (so
they do not add a pass or a network dependency). **Gate criterion on the
MacinCloud box (C-G, 2026-09-01): main's failure set is four — #4 plus three
`SafetyTests` (`notificationDropsReplyInBlockedSubThread`,
`notificationIngestZapJudgedByResolvedActor`,
`purgeNonWotQualifiedScrubsInMemoryItems`).** That set is environmental
(issue #57): the same commit run serially on a MacBook Air passes every
SafetyTests case with only #4 failing. Judge a concern against the box's
four; a fifth failure is the concern's. Future hermetic gate reports
compare against **530/1**. Post-2.4-open was 529/1; post-4.1 was 508/1; post-3.1 was 488/1; post-3.1-pre-review was 484/1;
post-HiddenRecipes / post-2.3 was 468/1; post-1.8b was 430/1; post-0.6
was 194/1.

**Note (2026-09-20, an argument for next time, not a rule change) —
proportionate gate evidence from the Phase 2 wave.** Eight full serial
`wispTests` runs on the MacBook Air that day (#119, #121, #122, #123,
#124, #125 ×2, #126 ×2, #128, #129 — the teammate's carry-over PRs rebased
onto main 4d89593) produced the identical result every time: the Air's
baseline pair (#4 plus #117) and zero new failures. The two events that
forced a re-run were **compiler warnings on lines the branch added**,
caught by the build, not by tests (#125: a no-op `await` on a synchronous
MainActor method; #126: a `private extension String` helper left
main-actor-isolated by default and called from a `nonisolated` enum). The
build is ~3 min of a ~22 min run; each full run also leaks ~12 GB of
`CFNetworkDownload_*.tmp` into the simulator app container (issue #91).
The proportionate gate this suggests: **build + a warnings scan
restricted to the branch's added hunks on every branch; the full serial
suite on branches that touch shared files (`FeedViewModel`, `EventStore`,
`ProfileViewModel`, `ComposeViewModel`, `SafetyFilter`, the relay pools)
and before any TestFlight build.** Recorded so the case can be made from
data when the gate is next discussed; the protocol above stands until
Seth changes it.

Default hermetic run is **`wispTests` only**. A bare `xcodebuild test` also
executes `wispUITests`; that target is **not** in the baseline. Isolated
stock `XCUIApplication().launch()` (`wispUITests.testExample`) passes on
clean main (~17s). The full UITests bundle, and a bare `xcodebuild test`
that reaches it after unit tests, can stall on parallel simulator clones
trying to launch `cooking.zap.app.UITests.xctrunner` — inherited, not
introduced by 1.8b (UITests sources last changed in 0.2 / initial commit).
Do not treat that stall as a gate failure; do not "fix" it in a feature
PR. Use:

```
xcodebuild -project wisp.xcodeproj -scheme wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.2' \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  -only-testing:wispTests test
```

**Live NIP-98 round-trip** (opt-in; hits `https://zap.cooking`). Uses an
ephemeral keypair — never a real nsec. Touch the sentinel, run only that
suite, then remove the sentinel:

```
touch wispTests/.nip98_live_enable
xcodebuild -project wisp.xcodeproj -scheme wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.2' \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  -only-testing:wispTests/Nip98LiveRoundTripTests \
  test
rm -f wispTests/.nip98_live_enable
```

**Acceptance signal is `owner: true` in the JSON body, NOT bare HTTP 200.**
`POST /api/membership/check-status` silently degrades to the public response
shape on a missing/invalid/mismatched NIP-98 signature rather than returning
401 — so a 200 with no `owner` field means the byte contract is wrong. A
verified ephemeral non-member gets `{"found":false,"owner":true}`.

**Live recipe publish** (opt-in; Concern 2.3). Uses an ephemeral keypair —
never a real nsec, never printed, never persisted. Touches public article
relays and `https://zap.cooking/r/{naddr}`. **Publish, verify, then delete
in the same process** — the key is held in memory until
`RecipePublisher.delete` (blanked replacement + kind-5) has been accepted
by at least one articles relay and a re-query of that coordinate is no
longer an `isRecipe`. A gate that only publishes leaves real recipe cards
on the production feed; the first 2.3 run did that (§7.13).

Why this shape, not the alternatives:
- A `t`-tag our own feed filter excludes would still render on zap.cooking
  unless the web also changed, and would stop proving the Recipes-tab path
  (that path *is* `#t zapcooking` + `isRecipe`).
- A test-only relay would not render on zap.cooking, so it would no longer
  prove the gate.

The leftover 2.3 probes (`d` prefix `ios-2.3-live-publish-`, eight
pubkeys, keys gone) are hidden client-side via `HiddenRecipes` — same
object Android already had, extended with a prefix matcher. That hide is
the safety net for events we can no longer delete, not a substitute for
cleanup. 3.1 and 2.4 live gates follow this same publish-verify-delete
protocol.

```
touch wispTests/.recipe_publish_live_enable
xcodebuild -project wisp.xcodeproj -scheme wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.2' \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  -only-testing:wispTests/RecipePublisherLiveTests \
  test
rm -f wispTests/.recipe_publish_live_enable
```

**Live recipe compose** (opt-in; Concern 2.4). Same publish-verify-delete
protocol as 2.3, through `RecipeComposeViewModel.publish` (the form path,
already-hosted image URLs — no Blossom re-host). Target
`RelayDefaults.defaults`, not the indexer union. Key held until the
coordinate is gone. Do not mint a `HiddenRecipes` prefix.

```
touch wispTests/.recipe_compose_live_enable
xcodebuild -project wisp.xcodeproj -scheme wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.2' \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  -parallel-testing-enabled NO \
  -only-testing:wispTests/RecipeComposeLiveTests \
  test
rm -f wispTests/.recipe_compose_live_enable
```

**Live saved-list write** (opt-in; Concern 3.1). Uses an ephemeral keypair —
never a real nsec, never printed, never persisted. Writes a kind-30001
Saved list (`d=nostrcooking-bookmarks`) to **`RelayDefaults.defaults`**,
not the indexer ∪ default union (§7.13). **Publish, verify, then delete
in the same process** — the key is held in memory until a kind-5 (plus an
emptied replacement) has been accepted and a re-query of
`30001:<pubkey>:nostrcooking-bookmarks` returns nothing. A hang or
timeout is a leak, not a failed test to retry. Do **not** add a
`HiddenRecipes` prefix as cleanup (§7.13).

```
touch wispTests/.recipe_bookmark_live_enable
xcodebuild -project wisp.xcodeproj -scheme wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.2' \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  -parallel-testing-enabled NO \
  -only-testing:wispTests/RecipeBookmarkLiveTests \
  test
rm -f wispTests/.recipe_bookmark_live_enable
```

**Live save-toggle write** (opt-in; Concern 3.1b). Same §7.13 protocol as
the 3.1 list gate: ephemeral key, `RelayDefaults.defaults`, hold the key
until kind-5 (`e`+`a`+`k`) is accepted and
`30001:<pubkey>:nostrcooking-bookmarks` is gone. Exercises `toggle`
(UI path) save → list carries the coordinate → unsave → gone → delete.

```
touch wispTests/.save_toggle_live_enable
xcodebuild -project wisp.xcodeproj -scheme wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.2' \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  -parallel-testing-enabled NO \
  -only-testing:wispTests/RecipeSaveToggleLiveTests \
  test
rm -f wispTests/.save_toggle_live_enable
```

**Live Nourish pantry canary** (opt-in; Concern 3.5). No key. Raw
unauthenticated WebSocket to `wss://pantry.zap.cooking` with
`NourishFilter.publicCorpus`. Expects `EOSE` and **no `AUTH`** — this
is also a canary for `isPublicNourishFilter`. Do not drive this through
`RelayPool.query` (that stack will AUTH if a key is in-process).

```
touch wispTests/.nourish_live_enable
xcodebuild -project wisp.xcodeproj -scheme wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.2' \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  -parallel-testing-enabled NO \
  -only-testing:wispTests/NourishLiveTests \
  test
rm -f wispTests/.nourish_live_enable
```

**Live NIP-56 report** (opt-in; Concern 4.1). Uses an ephemeral keypair —
never a real nsec. Publishes a kind-1984 to `RelayDefaults.defaults` only
(not the indexer union — that hung ~1030s in 3.1), verifies it, then
kind-5 deletes it and re-queries until the event is gone. Key is held
until cleanup confirms.

```
touch wispTests/.nip56_live_enable
xcodebuild -project wisp.xcodeproj -scheme wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.2' \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  -parallel-testing-enabled NO \
  -only-testing:wispTests/Nip56LiveTests \
  test
rm -f wispTests/.nip56_live_enable
```

**Live kind-10002 repair** (opt-in; Concern 1 / issue #1 Part B). Uses an
ephemeral keypair — never a real nsec. Seeds a kind-10002 on
`RelayDefaults.defaults` that carries a fake "decommissioned" host
(`wss://decommissioned-probe.invalid`, injected through
`RelayListRepair.Environment`; the production set stays empty) between real
user relays with `read` / `write` markers and a foreign `client` tag; runs the
repair; asserts the served list is the original minus that one `r` tag,
byte-for-byte, strictly newer; runs the repair twice more (marker → no-op,
marker cleared → clean, no republish); then kind-5 deletes **both** events
(`e` ×2 + `k`) and re-queries until gone. Key is held until cleanup confirms.

```
touch wispTests/.relay_repair_live_enable
xcodebuild -project wisp.xcodeproj -scheme wisp \
  -destination 'platform=iOS Simulator,name=iPhone 17,OS=26.2' \
  -skipPackagePluginValidation \
  CODE_SIGNING_ALLOWED=NO ONLY_ACTIVE_ARCH=YES \
  -parallel-testing-enabled NO \
  -only-testing:wispTests/RelayListRepairLiveTests \
  test
rm -f wispTests/.relay_repair_live_enable
```

---

## 1. The audit — inherited free vs net-new

This is the number that should drive scheduling. The Android Zap Cooking delta
is **~28,300 LOC across 117 Kotlin files**. Not all of it ports (Android-only
concerns like Amber/NIP-55 drop out), and iOS inherits more of the plumbing
than Android did — but plan against that order of magnitude, not against
"it's just a recipe screen."

### Inherited free from the Wisp iOS fork (do NOT rebuild)

| Capability | Swift symbol | Why it matters here |
|---|---|---|
| Kind-30023 article load + render | `ArticleViewModel`, `ArticleView`, `ArticleRoute`, `ArticleCache` | Recipe detail branches from this, exactly as Android branched `ArticleScreen` |
| **NIP-42 relay AUTH with `auth-required` retry** | `Nip42.buildAuthEvent`, `RelayPool.query` (L274, L593), `GroupRelayPool.publishWithAuthRetry` | ~~Big win~~ **Overstated — writes only** (§7.1). The subscribe/read path needed issue #6 (state machine landed on `issue-6/subscribe-auth`, §7.14); public Nourish/recipe reads turned out not to need AUTH at all (§ Nourish) |
| Outbox/inbox routing | `RelayScoreBoard`, `RelayPool`, `GroupRelayPool` | Recipe reads fan out over an articles-relay union; publish goes to write relays |
| Blossom media upload | `BlossomClient.upload` | Recipe cover images; GIF picks attach by URL instead (`GifSearch`) |
| Signing | `Signer.sign`, `Schnorr`, `NostrEvent.sign` | Local-key only — see Gate 0-D |
| Zaps / Lightning | `ZapSender`, `Nip57`, `WalletStore`, `SparkWallet`, `NwcWallet`, `Bolt11`, `LnurlResolver` | Also the biggest App Store risk — §4 |
| Lists (NIP-51) | `Nip51Lists`, `Nip51UserLists`, `NoteListRepository` | Saved recipes + cookbooks ride on this |
| Encrypted app data | `Nip78Backup`, `Nip44` | Meal planner + grocery lists are NIP-44 self-encrypted |
| Mute / safety / spam | `SafetyFilter`, `MuteRepository`, `SpamScorer`, `NSpam*` | OnlyFood filtering is mute-only (§7.3) |
| Hashtag feeds | `HashtagFeedViewModel`, `Nip51Hashtags` | OnlyFood feed is a hashtag feed with a curated tag set |
| Deletion | `Nip09`, `DeletionSender` | Recipe delete/tombstone |
| **Apple** sign-in (key recovery) | `AppleSignInManager`, `KeychainBackupService` | Google Sign-In removed (Concern 0.2); SIWA retained for iCloud Keychain nsec backup |
| Drafts + **scheduled posts** | `Nip37`, `DraftsViewModel`, `ScheduleSheet`, `DraftsScheduledView`; scheduling through `ScheduleApi` / `ScheduleSubmitter` / `ScheduledPosts` | Drafts are NIP-37 on relays. Scheduled posts go to Zap Cooking's scheduler API (`/api/schedule`, below), **not** a relay: Wisp's `wss://scheduler.nostrarchives.com` is gone and nothing dials it. Web is live on the same API, so one list is shared across clients |

### Net-new for iOS (the actual work)

Grouped by phase. Kotlin source → Swift target in §8.

- **Protocol:** `Nip98.swift` (+ header cache), `Nip22.swift`, `RecipeParser`,
  `RecipeSerializer`, `RecipeFormat`/`RecipeFormats` registry, `IngredientScaler`,
  `NourishParser`, `FoodHashtags`, `FoodTopics`, `FoodContentScorer`,
  `RecipeTagCatalog`, `HiddenRecipes`, `RecipeShare`, `RecipeDeletion`,
  `GroceryEvents`, `MealPlanEvents`, `Noffer`
- **API client:** `ZapCookingApi.swift` (~983 LOC on Android; the single
  highest-leverage file in the port)
- **Repos:** Recipe, RecipeBookmark, RecipePack, Nourish, Grocery, Planner,
  RecipePublisher, RecipeTrendCache, NoteReview*
- **UI:** Recipe feed / detail / compose / tag feed, RecipeCard, RecipeBody,
  Cook mode + timers, OnlyFood feed, My Kitchen (Saved / Published / Grocery /
  Planner / Nourish), Sous Chef, Cheffy (+ `CheffyIcon`), NourishCard,
  Nourish Explore, cookbook cards, food onboarding

---

## 2. Protocol & API contracts (source of truth)

Identical to Android — this section is the contract, not a summary of it.
**Corrections to the Android doc are marked ⚠️; the doc there has drifted from
its own code and the Swift port must follow the code.**

### Recipes (Nostr)

- **Recipe:** `kind 30023` (NIP-23 long-form). Feed filter
  `{ kinds: [30023], "#t": ["zapcooking", "nostrcooking"] }`
  (`zapcooking` = current, `nostrcooking` = legacy — support both).
- **Premium:** `kind 35000` + tag `zapcooking-premium`. **Deferred.** Bare
  `kind 35000` is **squatted by an unrelated app** on the public relays. If it
  is ever built, the filter MUST be tag-qualified (`#t: zapcooking-premium`),
  never bare kind.
- Content format is the canonical `# Title` / `## Details` / `## Ingredients` /
  `## Directions` / `## Chef's notes` markdown. `RecipeParser` is a byte-faithful
  port of the web `parseMarkdownForEditing`.
- Known real-world drift already baked into the Android parser contract —
  **port the tolerance, not just the happy path**:
  - `published_at` is **optional** (absent on all new `zapcooking` events,
    present on legacy `nostrcooking`) → fall back to `created_at`
  - `## Details` prep/cook/servings are **all optional and free-text**
    (`"10"`, `"30min"`) → never assume parseable units
  - category t-tags follow `<root>-<category>` (`zapcooking-italian`) plus a
    per-recipe `<root>-<slug>`
  - real d-tags contain `(`, `)`, `/` → **URL-encode at every route boundary**
- `d` tag = `slug(title)`, lowercase + spaces→hyphens ONLY (parens/slashes kept).
  Same title ⇒ same d-tag ⇒ **silently replaces** that author's existing recipe.

### Backend endpoints (base `https://zap.cooking`)

⚠️ **The auth model is mixed and has drifted since the Android doc was written.
Verified against `ZapCookingApi.kt` @ 4389530:**

⚠️ **This table's auth column is unreliable — it has been wrong twice** (Sous
Chef's URL import was listed as NIP-98 + member-gated and is anonymous; Cheffy
was listed as pubkey-in-body and has been NIP-98 since 2026-08-17, which also
broke Android's Cheffy in production — `zap_cooking_android#245`, audit
`#246`). Android's `ZapCookingApi.kt` is not a source of truth either: it is
the client that drifted. **Verify every endpoint against the web handler
(`zapcooking/frontend` `src/routes/api/**/+server.ts` at `origin/main`) and a
production probe before building against it**, and record the web commit you
verified against in the concern's report.

| Endpoint | Auth | Gate |
|---|---|---|
| `POST /api/extract-recipe/public` (`{url}` only) | **none** | free, per-IP 8/hr · 30/day (`extract-url` scope) |
| `POST /api/extract-recipe` (`type: url`/`image`/`text`) | ⚠️ **`url` mode: none** — the server gates only `image`/`text` (NIP-98 via `authedPost`); the web souschef page sends `type: url` with no Authorization header at all | `url`: free, same per-IP scope as `/public`; `image`/`text`: members; 401 → sign-in, 403 → members-only |
| `POST /api/zappy` (Cheffy) | **NIP-98, header optional** (frontend `04cf67cd`, 2026-08-17; body `pubkey` ignored; re-verified unchanged at `origin/main` 2026-09-02) | any active membership; absent header or verified non-member → **bare 403, no `code`** (`apiRejected(code:nil)`, rendered "not available right now" + retry, never a denial — a pantry outage is the same 403 because `hasActiveMembership` swallows errors as `false`, so the handler's fail-open branch is dead); invalid header → 401; whole-response, no streaming; `computeClient` |
| `POST /api/zappy/scan` (fridge photo → ingredients) | **NIP-98 required** (401 without) | members + per-IP 8/hr · 30/day (`code: RATE_LIMITED`); not built on iOS (C-E excluded it) |
| `POST /api/nourish` + `/nourish/scan` | **NIP-98 required** (401 without; a body `pubkey` is ignored; web `nourish/membershipCheck.ts`, verified 2026-12-19) | members, fail-closed. A 403 has no `code` and is also what a failed membership lookup returns, so confirm with `check-status` before telling anyone they are not a member |
| `GET /api/membership?pubkey=` | none | public batch read |
| `POST /api/membership/check-status` | **NIP-98** | success = `owner: true`; bad sig **silently degrades**, does not 4xx; `403` = server flag off |
| note-review / credit-invoice / credit-status | **NIP-98** | members |
| `GET /api/stats/recipes-by-week` | none | trend pill |
| `POST /api/schedule` (`{event, relay_mode, relays?}`) | **NIP-98 required**, `payload` tag over the exact body; the scheduled event's pubkey must be the header's | any account that can sign (not member-gated). Event signed on the device with `created_at` = publish time, 5 min to 90 days out (server floor 120 s). Limits: 50 pending, 30 creates/hour, 64 KiB, at most 4 `relays`. Kinds 1, 20, 21, 22, 1068, 1111, 6969, 30023 in `all` mode |
| `GET /api/schedule[?status=…]` | **NIP-98 required**, signs the bare URL (no query) | the caller's own rows, newest publish time first, at most 100, no paging. iOS asks for `pending` and `failed` |
| `DELETE /api/schedule/{id}` | **NIP-98 required** | only a `pending` row; `409 not_cancellable` carries the row's `status` |

**Scheduled posts contract.** The three `/api/schedule` rows are a summary of
`docs/schedule-contract.md` on `main` in `zapcooking/frontend`, which is the
source of truth and wins over this table: requests, responses, every error
code with suggested copy, NIP-98 rules, limits, known limitations. Verified
against the web handlers at frontend `5ccb9be` (2026-11-24) and a production
round trip (`ScheduleLiveTests`: schedule two hours out with a throwaway key,
list, cancel; it never posts; opt in with `touch wispTests/.schedule_live_enable`).
Three differences from the other endpoints here, all deliberate:
- **Error codes are in the body's `error` field**, not `code`. `ScheduleApi`
  decodes them itself; `ZapCookingApi.throwErrorIfNeeded` is not used.
- **Every request signs its own header.** `Nip98HeaderCache` is not used, and
  a 401 is retried once with a fresh header.
- **Known limitation:** a scheduled reply, quote or mention is broadcast to
  `nos.lol`, `relay.primal.net` and the author's own write relays only, not to
  the inbox relays of the people it tags.

No endpoint takes the caller's pubkey in the body any more: every member-only one
uses NIP-98.

**Extract-recipe response contract (verified against the frontend for 2.5):**

- Success is `{ success: true, recipe: NormalizedRecipe }` — a **structured
  object, never markdown**: `title/summary/chefsnotes/preptime/cooktime/
  servings` (strings, may be empty) + `ingredients/directions/tags/imageUrls`
  (arrays, may be empty). `imageUrls` is up to 5, og:image first. Canonical
  markdown is assembled client-side (web `createMarkdown`, iOS
  `SousChefViewModel.composeHandoffMarkdown`).
- Failure is `{ success: false, error, code }` with an 11-code vocabulary
  (`src/lib/extractErrors.ts`): `INVALID_REQUEST`, `INVALID_URL`,
  `UNSUPPORTED_URL`, `TEXT_TOO_LONG`, `SOURCE_BLOCKED`, `SOURCE_NOT_FOUND`,
  `SOURCE_UNAVAILABLE`, `SOURCE_TOO_LARGE`, `TOO_MANY_REDIRECTS`,
  `AI_UNAVAILABLE`, `INTERNAL`. All ride the additive envelope →
  `apiRejected(code:message:)`.
- ⚠️ **The 429 body carries no `code`** — it is
  `{ error: 'rate_limited', retryAfter, scope }` (`ipRateLimit.server.ts`),
  so classification is by status (→ `.rateLimited(retryAfter:)`). The web
  souschef page gets this wrong (renders the literal `rate_limited`); do not
  copy it.
- There is no URL allowlist — any public http(s) URL passes the server's
  SSRF guard. Known-good sites (UA-fix comment in `parseRecipe.server.ts`):
  AllRecipes, Bon Appétit, NYT Cooking — and per-site fetches still flake
  (AllRecipes returned `SOURCE_UNAVAILABLE` on 2026-09-01 while Bon Appétit
  extracted cleanly).

**Timeouts:** every AI endpoint goes on the **long-timeout client
(`HttpClientFactory.computeClient`, 75s)**, not the general 15s one. The 75s is
**margin**, not a measured need: on 2026-09-02 (C-E Gate 2, box → production)
Cheffy answered turn 1 in 3.5s (500 chars), turn 2 in 2.2s (567 chars), and a
1840-char structured `hungry` recipe in 5.9s — nothing near 15s. The headroom
is for a 2000-char prompt with 12 turns of history, `format` mode at its 10k
char cap, and Nourish (LLM + awaited pantry publish), where Android did see the
general client time out. Keep 75s — a timeout on a paid feature is worse than
headroom — but do not cite "routinely exceeds 15s" for Cheffy chat; cite these.

### NIP-98 (the linchpin — net-new on iOS)

Kind 27235. `u` tag, `method` tag, optional `payload` sha256 for POST bodies,
fresh `created_at`, header `Authorization: Nostr <base64(event)>`.

**Match the web verifier's byte reconstruction exactly.** The known footguns,
already paid for on Android:

- the `u` tag is `origin + pathname` **ONLY** — `normalizeUrl` drops the query
  string and fragment and strips a trailing slash on non-root paths
- canonical auth-event JSON is key-ordered `id,pubkey,created_at,kind,tags,content,sig`
  with `created_at` as a **number**, base64'd behind the `Nostr ` prefix
- reference client: frontend `$lib/nip98 signNip98AuthHeader`;
  verifier: `src/lib/nip98.server.ts`

Port Android's `Nip98Test` goldens **verbatim** into `wispTests/` before writing
the implementation. This is the one file where a test-first order is mandatory.

### Nourish (relay-read now; compute deferred)

Read path: **kind 30078**, author = the fixed Nourish service pubkey
`fdd263f69f9e95a2a0a58ec3e7e8053011214fa66007d93b26d2f4717d31917b`, on
**`wss://pantry.zap.cooking`**, via **`RelayPool.query`** (not
`GroupRelayPool`). The pinned public filter is
`authors=[service]` + `kinds=[30078]` exclusively (`NourishFilter.publicCorpus`).
`#d` / `#l` / `limit` only **narrow**; they do not AUTH-gate
(member-relay `isPublicNourishFilter`). Content is JSON scores;
**trust the stored `overall`**, don't recompute.

My Kitchen › Nourish is an **entry card** into Nourish Explore (corpus
read, `limit=200`). Recipe detail fetches one score by
`#d = "nourish:30023:<author>:<dTag>"`. A miss is **quiet absence**,
never an error. An unexpected AUTH challenge on the pinned REQ is an
**explicit error**, never an empty screen.

⚠️ **Corrected (Concern 3.5 / C-B Phase 1 probe):** Pantry does **not**
require NIP-42 AUTH on every read. A filter pinned to the service
author + kind 30078 is public unauthenticated. Issue
https://github.com/zapcooking/zapcooking_ios/issues/6 **no longer
blocks Nourish read** — that issue is the `GroupRelayPool` subscribe
path; Nourish does not use it. `RelayPool.query` already re-fires
after AUTH.

Scoring a recipe that has no score (`POST /api/nourish`, NIP-98, member-gated)
is behind `nourishScoringEnabled`. It only happens on a tap, never on a miss.

Scores are **8 dimensions**: gut, protein, realFood, antiInflammatory,
bloodSugar, immuneSupportive, brainHealth, heartHealth + stored overall.

Pantry policy detail (issue #6 Phase 1, Sep 1; member-relay
`rejectFilterPolicy`, verified by live probe against deployed pantry): three
shapes are served unauthenticated — (a) filters pinned to **exactly**
`authors=[NOURISH_SERVICE_PUBKEY]` AND `kinds=[30078]` and nothing broader
(`isPublicNourishFilter`); (b) recipe reads (`kinds=[30023]` only); (c) group
metadata (39000–39009) and public-group content. Any broader shape (extra
kinds, extra/missing authors) falls back to auth-gated. What still requires
NIP-42: member/private NIP-29 group content, and member app-data reads (kind
30078 with `authors=[self]` — grocery/planner). Those ride issue #6 (landed
in #53, §7.1/§7.14) — a members-only-read prerequisite. 3.5 uses
`RelayPool.queryReportingAuth` with the pinned public filter so an
unexpected challenge surfaces as an error.

### iOS key recovery (Concern 0.2)

Continue with Apple is the cloud recovery path. Architecture:

- **Identity:** `AppleSignInManager` → stable `ASAuthorizationAppleIDCredential.user`.
- **Ciphertext store:** Keychain service `com.wisp.apple-backup`, account
  `wisp_bk_<uuid>`, value = NIP-44 ciphertext of the hex nsec.
- **Sync:** `kSecAttrSynchronizable = true` +
  `kSecAttrAccessibleAfterFirstUnlock` → **iCloud Keychain** (E2E Apple circle
  of trust). Not CloudKit. Not device-only.
- **Local active key:** `NostrKey` / `com.wisp.nostr` uses
  `WhenUnlockedThisDeviceOnly` and is wiped on delete/reinstall; recovery
  re-hydrates from `com.wisp.apple-backup` after SIWA + PIN.
- **KDF:** `BackupCrypto.deriveBackupKey(appleUserID:pin:)` (PBKDF2 600k,
  salt context `wisp-apple-backup`).
- **`AppDataWipe` deliberately does not clear `com.wisp.apple-backup`** — only
  `com.wisp.nostr` — so logout leaves cloud backups intact.
- **Not interchangeable with Android Drive backups.** Android still uses Google
  Drive `appDataFolder` + salt context `wisp-google-backup`. Same PIN on both
  platforms will **not** cross-decrypt. An account created via Android Drive
  cannot be restored on iOS via Continue with Apple (and vice versa). Manual
  nsec export/import remains the cross-platform bridge.

Google Sign-In / `DriveBackupService` / `GIDClientID` were removed from iOS;
Gate 0-G is moot.

### Relays (role-based — do NOT collapse to one set)

- `default`: `nos.lol`, `relay.primal.net`, `relay.nostr.net`
- `members`: `wss://pantry.zap.cooking`
- `discovery`: `nostr.wine`, `relay.primal.net`, `purplepag.es`
- `profiles`: `purplepag.es`
- `articles` (**recipes**): `relay.primal.net`, `nos.lol`, `nostr.wine`,
  `eden.nostr.land`, `relay.noswhere.com`
- `feed` (**Fresh**): `wss://feed.zap.cooking` — read-only, curated, its own
  socket, never authenticated. See "Fresh feed relay" below.

**Recipes live on the public article relays, not on Pantry.** Adding Pantry as
the members relay is correct; replacing the aggregators breaks recipe loading.
Treat `articles` as a **union** — coverage is uneven (`nostr.wine` has returned
0 on live probes).

⚠️ **Corrected (Concern 1 / issue #1, Sep 7) — `relay.damus.io` is NOT
decommissioned.** Earlier revisions of this note and of Concern 0.2 asserted
the relay "shut down end of July 2026". A live probe on **2026-09-07 17:07
UTC** from a real websocket client (websocat) completed the handshake,
answered `["REQ",…,{"kinds":[1],"limit":3}]` with events whose `created_at`
were within 5 s of wall-clock, and sent EOSE; NIP-11 reports
`strfry 1.1.0-1-g691a533f11eb`. The evidence behind the shutdown claim was an
HTTP/1.1 upgrade attempt with hand-rolled headers, which Cloudflare answers
with **503** — an artifact of that probe shape, not of the relay. PR #2
stripped a working relay from 35 files on that basis, and Android #205 did the
same. This is the ninth correction to this document and the first that
originated from Seth's own claim rather than from the inherited Android doc.
The removal stands as shipped; whether damus goes back into the default sets
is §9 open question 10, not part of Concern 1. The rest of the paragraph is
kept as the record of what was done: sole-relay at exactly one site
(`SearchViewModel.engagementFallbackRelays`), resolved by collapsing onto
`RelayDefaults.fallbacks`; every other site was co-listed. `notify.damus.io`
does not appear in this codebase — that host is Android-only
(`RelayPool.kt:502`).

**Decommissioned relays are a probe question, not a list question.**
`RelayDefaults.decommissioned` (Concern 1) exists for relays we would
otherwise re-sign out of a user's existing kind-10002 and **ships empty**; an
entry needs a confirmed shutdown (host no longer resolves, or an operator
announcement) with the probe date in a comment. A 503 on an HTTP upgrade is
not evidence. For *origination* — the sign-up fallback path — the fallback
set is run through the same kind-20242 write probe RelayProber uses and only
passers are published (`RelayProber.probedFallback`), so no constant is ever
signed into a public relay list unprobed.

### Fresh feed relay (`wss://feed.zap.cooking`) — contract as measured

**Probed 2026-11-10 00:51–01:38 UTC** from a plain WebSocket (python
`websockets` 16.1.1), no key, read-only: only `REQ` and `CLOSE` were sent,
never `AUTH`, never `EVENT`. Everything below is what the relay did on that
date, not what `frontend/src/lib/freshFeed/relay.ts` says it does; where the
two differ it is marked **≠ web**. Re-probe before relying on a number.

**Role.** A new relay role, `feed`, alongside §2's `default` / `members` /
`discovery` / `profiles` / `articles`. It is read-only (`restricted_writes:
true`) and is never a publish target, a relay hint, or a member of any other
set. iOS reads it over its own socket and **never answers AUTH on it**
(Cook+ tier is off on iOS, Guideline 2.1(b); a login also tells the relay
who is reading).

**NIP-11** (`GET https://feed.zap.cooking`, `Accept: application/nostr+json`,
~7 KB):

- `limitation`: `max_limit: 500`, `auth_required: false`,
  `payment_required: false`, `restricted_writes: true`.
  `supported_nips`: 1, 9, 11, 42, 50, 86, 98, 32.
- `topics.namespace`: `"cooking.zap.topic"`.
- `topics.parents[]`: 10 groups `{slug, name, count_14d, topics[]}`; each
  topic `{slug, name, count_14d}` (3–5 per group, 44 topics). A group's
  `count_14d` is not the sum of its topics (posts carry several labels).
  Zero counts occur (`sauerkraut`, `canning`, `foraging`).
- `topics.featured_topics[]`: 7 × `{slug, label}`; a slug may be a group
  (`meat-seafood`) or a topic (`pasta`).
- `topics.suggested[]`: 8 × `{slug, label, blurb, count_14d, image,
  image_post}`. `image` is a third-party media URL (blossom / nostr.build);
  `image_post` is the event id the picture came from.
- The description also advertises `POST /trust {"pubkeys": […]}`. iOS does
  not call it: it would send the reader's pubkey to the relay.

**AUTH.** `["AUTH", <challenge>]` arrives unprompted within the first frame
after connect, before any `REQ`. The same challenge is **sent again
immediately before every `CLOSED auth-required:`** on that connection
(**≠ web**, which assumes one challenge at connect). A client that signs
whatever challenge it sees would therefore log in on connect *and* on every
refused request. The Fresh client drops `AUTH` frames unread.

**Free window (no AUTH).**

| Request | Relay's answer |
|---|---|
| `{kinds:[1,30023,1068], since: now−14d, limit: 30}` | 30 events, newest first, `EOSE` in 25–70 ms |
| same, `until` = oldest of previous page (inclusive) | 30 events, exactly 1 repeat (the boundary post); repeat until a short page |
| last page | short page (7), then the same request again returns the 1 boundary post |
| `until` < relay's `now − 14d` (any `since`, any kinds except a 30023-only filter) | `AUTH` frame, then `CLOSED "auth-required: posts older than 14 days are for Zap Cooking members; log in with NIP-42"`. Exact to the second: `until = floor − 1` closes, `until = floor` is `EOSE` |
| `since` older than the floor | not refused; kind 1 is silently clamped to the window |
| mixed kinds with **no `since`** and `until` ≥ floor | `EOSE`, but long-form older than the floor is included (366 of 500 in one probe). This is why every feed request carries `since` |
| no `limit` | 100 events |
| `limit` > 500 | 500 |

Window on probe day: 616 events (534 kind 1, 82 kind 30023, 0 kind 1068),
119 authors, 22 pages of 30. At most 2 posts shared a second. The floor is
the relay's clock: a page request whose `until` has aged past the floor
while the reader sat on the feed, or on a device whose clock runs slow,
gets the `auth-required` close. **Treat `auth-required` on a feed page as
"the floor", never as an error and never as a prompt.**

73 of the 82 long-form events in the window came from one author and carry
a `published_at` older than the floor (some by decades). Web's `isOldEdit`
drops these from the newest-first feed; without that rule they are 12% of
the window.

**Long-form at any age.** `{kinds:[30023], "#t":["zapcooking","nostrcooking"]}`
with no `since` is answered without AUTH: 620 events (1.8 MB), 2 pages at
`limit: 500`, oldest 2023-09. `until` older than the floor works here.
**≠ web / NIP-11 wording:** the exemption is by *kind*, not by recipe tag —
`{kinds:[30023]}` with no `#t` also returns everything, including long-form
with no recipe tag (45 of the newest 500; blog posts among them). Only the
`#t` filter makes it "recipes".

**Topic preview** (`search: "topic:<slug>"`, group or topic slug):

- Returns the newest ≤ 5 posts in the window. `limit: 30` still returns 5;
  omitting `since` still returns 5 (not refused); omitting `kinds` works.
- Any `until` → `AUTH`, then `CLOSED "auth-required: topic: search beyond
  the preview is for Zap Cooking members; log in with NIP-42"`. A preview
  cannot page.
- A topic with nothing in the window → `EOSE`, 0 events.
- Unknown slug → `CLOSED "invalid: unknown topic <slug>"` (**≠ web**:
  `stateOf()` maps this to "unavailable"; it is a permanent answer, not a
  connection failure — don't retry it).
- Ten previews back to back on one socket: all answered in ~25 ms, no
  throttle observed.

**Live tail.** `{kinds:[…], since: now}` → `EOSE`, then the subscription
stays open for an unauthenticated socket. Held 45 minutes with no client
frames after the `REQ`: the relay sent a WebSocket ping every 30 s (90 of
them, each answered by the client library's automatic pong) and never
closed it; the probe closed it. Two live subscriptions and a page request
ran concurrently on one socket.

Two posts arrived during the hold. One was delivered 13 s after its
`created_at`; the other **827 s (about 14 minutes) after** (**≠ web**,
whose `revive()` resubscribes from `newest seen + 1`). The relay admits
posts some time after they are written, so a post can arrive with a
`created_at` older than one already shown. A client that resumes a lost
tail from the newest timestamp it has seen will miss those; resume with an
overlap and de-duplicate by id.

**Kinds on the relay.** Kind 6: none, at any age. Kind 1068: none, at any
age. Kind 35000: exactly one event (2026-02, older than the window). Kind 0
and kind 5 are served but only when created inside the window (2 of 21
page-1 authors had a kind 0): **profiles do not come from this relay**.
Kinds 7 / 9735 / 1 replies by `#e`: none — engagement does not come from
this relay either. Kind 1985 (topic labels) → `CLOSED "auth-required: topic
labels is for Zap Cooking members; …"`. Kinds 3 / 10002: none.

**Spotlight supply (probed 2026-11-11 12:35 UTC).** One socket, no key:
the client sent only `REQ` and `CLOSE` (90 frames). One `AUTH` challenge
arrived and was left unanswered. The probe made one feed request,
`{kinds:[1,30023,1068], since: now−14d, limit: 200}`, which returned 188
posts after web's `isOldEdit` rule, newest first. It then made one preview
per leaf topic (`search: "topic:<slug>"`) for all 44 leaves of the relay's
`topics.json` (feed-relay 3d1e5db). Every preview ended in `EOSE`; none
answered `invalid:`.

- Preview sizes: 37 topics returned 5 posts, one returned 4 and one 3,
  three returned 1, and two returned 0 (`sauerkraut`, `foraging`). That is
  195 posts, 152 distinct; 34 posts belong to more than one topic. Kinds:
  147 kind 1 and 48 kind 30023.
- The first 30 / 60 / 90 feed posts reached back 13 / 39 / 65 hours.
- "Fills" means three posts left by distinct authors after the feed posts
  are excluded (web `spotlightPosts`).

| Feed posts on screen | Preview posts already in them | Topics that fill a 3-post spotlight | Spotlights with no post repeated across cards |
|---|---|---|---|
| first 30 | 35 / 195 | 32 / 44 | 26 |
| first 60 | 76 / 195 | 19 / 44 | 17 |
| first 90 | 100 / 195 | 14 / 44 | 13 |

The last column counts cards built one after another. Each card also
excludes the posts earlier cards showed, and two cards in a row never come
from the same parent group.

- At the first-30 cut, 23 topics had no preview post in the feed and two
  (`vegetables`, `desserts`) had all five there. At the first-90 cut, ten
  topics had all five in the feed.
- Some topics can't fill even with nothing on screen, because their posts
  come from too few authors (one post per author): `wine` (5 posts, 0 in
  the feed), `cookies`, `vegan` and `homesteading`.
- The rhythm asks for about one spotlight per 16 posts (alternating with
  the recipe box): about 1 in 30 posts, 3 in 60, 5 in 90. Supply covers
  that on a first visit at every depth.
- Repeat visits were simulated on the same snapshot, with no new posts and
  the shown-state carried over. A reader who scrolls 90 posts gets 5/5,
  5/5, 3/5, then 0/5 spotlights. Readers who stop at 30 or 60 get their
  1 or 3 spotlights on all five simulated visits. In practice the relay
  adds about 44 posts a day (616 in 14 days), which refills previews.
- This is one snapshot, not a distribution. A thin topic costs one preview
  request and is marked used, and a spotlight build tries at most four
  topics.

**Not measured** (needs a member login, which iOS never performs): the
`restricted:` close, full topic feeds, history, labels.

**iOS rules that follow (Seth, 2026-11-09).**

- Free tier only: no login to this relay, and no membership copy, pitch,
  floor card or link-out. `FeatureFlags.feedRelayLoginEnabled` is `false`
  and `Nip42.buildAuthEvent` refuses the host (both land with PR #189).
- Its own connection, never the shared pool. `AUTH` frames are dropped.
- Kinds `[1, 30023, 1068]`. Kind 35000 is not requested. Polls are tested
  from fixtures, since the relay has none.
- Every feed request carries `since` = now − 14 days. Recipes are the one
  request without it, and always carry the `#t` filter.
- Event id and signature are verified in the Fresh client (web's
  nostr-tools does; the rest of the iOS app does not).
- Web's `isOldEdit` rule is ported unchanged.
- v1 has no topic chip row and no topic screen: topic previews feed
  spotlight cards only.
- Special cards (Seth, 2026-11-11). Behind `freshSpecialsEnabled`, which
  is off.
  - Already-shown state is per account and in the account wipe list.
  - A card whose anchor post is hidden moves up one post.
  - Spotlight posts get Report and Block.
  - A topic that answers `invalid:` counts as used.
  - Box cards and the finish-line recipe row exclude each other's recipes.
  - No chip row, and no topic preview screen in this version.
- Nothing about viewing leaves the device.

The probe's raw frames were not committed. To re-measure, open a plain
WebSocket with no key and send the requests in the tables above.

---

## 3. Priority order — what ships in v1

Ranked. The cut line is after P1.

### P0 — Blocking. Nothing ships without these.
1. Fork hygiene: bundle ID + team (**0.1 done**), dead relays, Wisp infra, rebrand
2. Deployment-target decision (Gate 0-C) — **answered: iOS 18.0**
3. App Store payments posture (§4) — decided **before** any UI work, because
   it determines whether the wallet tab survives
4. Recipe read path: parser → repository → detail screen
5. Recipe feed + tag browse (the app's reason to exist)
6. Compliance surface: NIP-56 reporting on all content, privacy policy link
   in-app, account deletion link, App Review demo account

### P1 — Must-have for a credible v1 (this is the differentiation)
7. Recipe compose (create from scratch) + publish
8. Sous Chef URL import → preview → save
9. Saved recipes + "My Kitchen" hub (Saved / Published minimum)
10. OnlyFood feed (the foodstr social layer)
11. Nourish **read** (Explore + recipe-detail card; pantry public filter;
    issue #6 does not block)
12. Cook mode + timers
13. Food-first onboarding (topics, creator starter pack, save-a-recipe) —
    topics + creators landed in Concern C-J; save-a-recipe still open

### P2 — Fast follow after approval
14. Cheffy chat (+ save-to-recipes hand-off)
15. Nourish **compute** (`POST /api/nourish`) — Explore already shipped in 3.5
16. Grocery lists + meal planner
17. NIP-22 comments on recipes
18. Recipe trend pill, Memories, recipe packs / cookbooks

### P3 — Deferred, tracked so they aren't lost
19. Note Review (Cheffy note critique) + Lightning credit purchase — **this one
    is an App Store landmine, see §4.3**
20. Premium recipes (kind 35000) — blocked on real events existing
21. CLINK / noffer payments
22. Cookbook AI intro — blocked on recipe packs
23. Recipe edit-in-place

**Rationale for the cut line:** the historical App Store rejection was
**Guideline 4.2 (minimum functionality)** against the Capacitor wrapper. The
defense is not feature count — it's *native depth*. A polished recipe reader +
creator + food feed with real native gestures, offline cache, and haptics beats
a broad-but-shallow port of everything. Ship P0+P1, get approved, then land P2
as updates.

---

## 4. App Store constraints — the section Android didn't need

This is the highest-risk part of the project and it shapes the architecture, so
it is decided **before** Phase 1, not at submission time.

### 4.1 Guideline 4.2 — Minimum Functionality (the historical rejection)

The Capacitor build was rejected repeatedly. Native SwiftUI clears 4.2 on its
own, but reviewers look for *app-like* behavior. Concretely, the v1 must have:
native navigation stacks (already there), gesture-driven interactions, haptics,
offline cache behavior (ObjectBox is already there — make it visible: recipes
should render from cache with no network), and no web view carrying the primary
experience. **Do not embed `zap.cooking` in a `WKWebView` for any core feature.**

### 4.2 Guideline 3.1.1 — zaps (the Damus precedent)

In 2023 Apple forced Damus to remove **zaps on posts**, treating tips connected
to digital content as IAP-requiring; zaps at the **profile** level were allowed.

The practical landscape has moved since. <cite index="18-1">Primal ships a built-in non-custodial Lightning wallet on iOS and its zap support is central to the app</cite>, and <cite index="20-1">Primal v3.0 in March 2026 added zap-based poll voting and NIP-47 NWC wallet support</cite> — so post-level zaps are evidently being approved in practice today. But that is precedent-by-observation, not a written guideline change, and review is uneven.

**Precedent on record (C-G, 2026-09-01):** upstream Wisp — the fork this app
is built on — ships post-level zaps on the App Store today, and so does
Primal. `FeatureFlags.zapsOnPosts` ships **`true`**; the `ZapGate` seam is a
contingency, not a decision to remove them. If 3.1.1 is ever raised, that
precedent is the argument, and the flip is the fallback.

**Ruling: ship zaps, but behind a kill switch.** Mirror Android's
`MEMBERSHIP_LINKOUT_ENABLED` pattern with a compile-time flag
(`FeatureFlags.zapsOnPosts`) that collapses post-level zap affordances to
profile-level only. If review pushes back, the fix is a flag flip and a
resubmit, not a refactor. Budget one rejection round.

### 4.3 Guideline 3.1.1 / 3.1.3(b) — selling Cook+ and AI credits

Seth's stated target architecture is already the safest one available:
**the app sells nothing in the app.** Users buy Cook+ on the web; the app
reads the pubkey-keyed entitlement server-side and unlocks the member
features. That is the Guideline 3.1.3(b) multiplatform-services shape.
Cook+ is the only paid tier (Pro Kitchen is gone from the membership page);
app copy says "Cook+", never "Pro Kitchen".

**Ruling (Seth, 2026-12-18, replacing the v1 "ship no link" rule): Cook+
features and a web-membership link on the US storefront only.** US
storefront apps may link to an outside purchase without an entitlement
(since May 2025). Outside the US, linking out to a web checkout for digital
goods generally still needs the StoreKit External Purchase Link
Entitlement, and unlocking web-bought features without IAP is the 3.1.3(b)
problem App Review raised under 2.1(b) on 2026-10-26 (PR #177). So:

- **Region gate, fail closed.** `CookPlusRegion` reads
  `Storefront.current?.countryCode` once at launch and follows
  `Storefront.updates` for the session; only `"USA"` is the US. No answer
  yet, nil, an error or any other code is not US. Nothing is persisted, so
  every launch starts not-US; a late answer turns the features on when it
  arrives, and a change to a non-US storefront turns them off mid-session.
  The unit-test host never starts it; tests inject the storefront.
- **Cook+ features = flag ∧ US storefront.** Cheffy
  (`CheffyGate.entryVisible`), Note Review (`NoteReviewTrigger.isEligible`)
  and alt-text AI (`AltTextAiGate.visible`) each require their
  `FeatureFlags` value AND `CookPlusRegion.shared.isUSStorefront`. Outside
  the US the app behaves exactly as it did after PR #177: no entry points,
  no Cook+ copy, no price, no mention of buying — **for members too**.
  The one exception is Settings → Account → Delete Account, which names
  Cook+ as a separate web record for an existing customer.
- **The member badge is US only too** (Chief, 2026-12-25). The chef hat after
  a name on a profile (`MemberBadges`), Founders included, needs
  `CookPlusRegion.shared.isUSStorefront`: anywhere else, or before the
  country is known, there is no hat and no lookup. It isn't a button.
- **The link.** On the US storefront, a non-member message carries one
  "Get Cook+" button (`CookPlusMembershipLink`) that opens
  `https://zap.cooking/membership` in Safari (external browser, never an
  in-app web view). It appears only under: the Cheffy gate screen for a
  verified non-member, the Cheffy in-chat `NOT_MEMBER` bubble, the Note
  Review `NOT_MEMBER` gate, and the alt-text editor's "Cook+ members
  feature." notice. Watch-only accounts, the bare-403 "unavailable"
  message and sign-in prompts get no link. No banners, no pop-ups.
- **No purchase UI, no checkout, no price displayed in-app**, US included.
- **Kill switch: `FeatureFlags.membershipLinkoutEnabled`.** The US rules
  for external links are still being decided in court (the Supreme Court
  took the Epic contempt question in June 2026). If they tighten, flip the
  flag to `false` and resubmit: every non-member message goes back to
  message-only, with no other change.
- **`feedRelayLoginEnabled` (member NIP-42 login to `feed.zap.cooking`)
  stays `false`.** It is a separate unlock and the next concern; it needs
  the same `isUSStorefront` check before it is turned on.
- **`requestCreditInvoice` / `checkCreditStatus` (Lightning pay-per-use for
  Note Review) must NOT ship on iOS.** Paying Lightning in-app to unlock
  an in-app AI feature is the single clearest 3.1.1 violation in the whole
  Android codebase. It is P3 for a reason. If it ever ships, it ships as IAP.
  `noteReviewCreditPurchaseEnabled` stays `false`
  (`ZapGateTests.creditPurchaseStaysOff`).

### 4.4 Other iOS-specific requirements

- **Sign in with Apple** is **no longer required by Guideline 4.8** — Google
  Sign-In was removed (Concern 0.2), so no third-party login remains. SIWA is
  **retained as the key-recovery path** (iCloud Keychain + PIN); see §2
  "iOS key recovery".
- **Account deletion in-app** (Guideline 5.1.1(v)). `zap.cooking/delete-account`
  is live and is the Android answer; iOS needs it reachable *in-app*, not just
  as a policy link.
- **Content reporting + blocking** (Guideline 1.2, UGC). Android's NIP-56
  reporting is wired only into group rooms — **do not repeat that gap.** iOS
  needs Report on feed posts, recipes, and profiles from day one. UGC apps get
  rejected for this routinely.
- **Privacy policy link in-app** and an accurate **App Privacy nutrition label**.
  ⚠️ The published privacy policy has two known-false claims about not
  retaining user content on centralized servers, contradicted by the OpenAI
  forwarding paths and the pubkey-keyed membership/credit records. **The policy
  must be corrected before the App Privacy label is filled out**, or the label
  will be wrong too. This is a web-repo task that blocks iOS submission.
- **Age rating**: the Market is 18+ gated on web; the stated app floor is 13+.
  Confirm the rating matches what the app actually exposes.
- **Encryption export compliance** (Concern C-G, 4.5):
  `ITSAppUsesNonExemptEncryption` = **`true`** in `Info.plist` and
  `ShareExtension/Info.plist`. Reasoning, so nobody re-derives it:
  - Apple's definition of `NO`: the app, *including linked third-party
    libraries*, uses no encryption or only encryption exempt from export
    documentation — in practice "limited to what the OS provides" (HTTPS via
    `URLSession`, CryptoKit) or limited to authentication / digital signature
    / decryption-only / banking / medical / IP-protection uses.
  - What we ship, and why none of that fits: `ChaCha20.swift` is an in-app
    implementation of a standard cipher used for **confidentiality** (NIP-44
    DMs, private lists, the iCloud key backup ciphertext); `swift-secp256k1`
    (libsecp256k1) does Schnorr signing *and* ECDH conversation keys for
    NIP-04 / NIP-44; the Breez Spark SDK is a binary Lightning stack with its
    own crypto. Signing alone would be exempt; encrypting messages is not.
    Apple's own table: "industry standard algorithm, not provided within the
    Apple operating system" → non-exempt, French declaration only if
    distributing in France, no CCATS (that is for proprietary algorithms).
  - Consequence: the key being present (either value) is what stops the
    per-upload questionnaire. With `true` and no
    `ITSEncryptionExportComplianceCode`, expect App Store Connect to ask once
    per build until the app-level **App Encryption Documentation** is set in
    App Information (standard algorithms, mass market) — a one-time answer,
    no Apple review, no code issued for standard algorithms. If a French
    declaration is filed Apple returns a compliance code; add it to the plist
    then. Seth's compliance action, outside the app: the annual BIS/NSA
    **self-classification report** (due 1 February) that mass-market
    standard-crypto apps owe under License Exception ENC.
  - The only honest route to `false` is EAR §742.15(b) "publicly available"
    source (the repo is public) — that requires an email notification of the
    source URL to BIS and NSA *before* relying on it, and does not obviously
    cover the Breez binary. Not taken. Nostur ships `false`; Damus sets
    nothing. Precedent-by-observation, not a reason.

---

## 5. Phases (stop-gated; one concern per PR)

### Gate 0 — decisions Seth owns, before any code

| # | Decision | Why it blocks |
|---|---|---|
| **0-A** | **Answered: `cooking.zap.app` / team `Z26TJQZZWC`.** Matches the live AASA/passkey binding. There is no shipped App Store listing (Capacitor never passed review); an orphaned ASC draft will be reused — not a migration. | Permanent once shipped. Also drives the AASA/passkey binding. |
| **0-B** | **Answered / moot.** Capacitor never passed review, so there is no live listing to replace or coexist with. Native app reuses the orphaned ASC draft under `cooking.zap.app`. | No cutover plan required |
| **0-C** | **Answered: iOS 18.0.** Measured at 18.0 and 26.0 under Xcode 26.3 / Sequoia: identical breakage class (Swift 6.2.3 type-checker — fixed in Concern 0-C-pre / PR #3); **zero** `@available` in source; **zero** availability errors at 18.0. Hard dependency floor is ObjectBox at iOS 15. Xcode 26.3 is the Sequoia ceiling (cannot ship/build against an iOS 26.4 deployment target here). iPad support retained deliberately (`SUPPORTED_PLATFORMS` unchanged; only `IPHONEOS_DEPLOYMENT_TARGET` lowered; `MACOSX_DEPLOYMENT_TARGET` left alone). | Unblocks addressable-base sizing for every screen after |
| **0-D** | **Read-only accounts.** iOS `Signer` is **local-key only** — no NIP-46 bunker, no NIP-55 (that's Android/Amber). Decide whether iOS supports a watch-only mode at all. Android gates NIP-98, Nourish, and recipe publish on "account has a signing key." | Determines how many `canSign` branches exist |
| **0-E** | **Tab architecture.** Wisp is 5 tabs: home / wallet / search / messages / notifications. Food-first needs Recipes and Kitchen. Proposal: **Recipes / OnlyFood / Search / Kitchen / Notifications**, with Wallet and Messages moving into the sidebar drawer. This also reduces §4.2 zap surface area. | Every route lands somewhere |
| **0-F** | **Zaps-on-posts** ship-or-flag (§4.2) | Kill switch must exist before the flag is needed |
| **0-G** | **Moot / struck.** Google Sign-In was removed from iOS (Concern 0.2), so no Google Cloud iOS OAuth client is needed. Remaining open piece under this number if reused later: Apple **release + distribution certs** only. | — |
| **0-H** | ✅ **RULED (Seth, Aug 9): *"DMs should be open to any relay."*** Resolves all three parts — **(a) no**, we do not publish a kind-10050 on a member's behalf; **(b) moot**, there is no default value because there is no default list; **(c) moot**, nothing to reschedule. Publishing a kind-10050 *is* the act of narrowing a member's DM delivery to a named relay set, so "open to any relay" is the state of not having one. The member keeps the capability — `RelaySettingsView` already adds and broadcasts DM relays on their instruction (`:286`) — we simply stop guessing on their behalf. **Build spec: Concern 0.8.** *Reading note, correct me in one word if wrong:* the ruling could instead have meant "widen our DM read subscription to every relay." I did not take that reading — `MessagesViewModel:113-119` documents why the read set is bounded (an unbounded `kind:1059` REQ pinned open on every relay floods the main actor and starves the shared connection pool), and the ruling answers the seeding question that was on the table. **The definition and evidence below stand as the record of why.** ⤵<br><br>This is **not** a client-side constant. The app **signs and publishes a replaceable kind-10050 into the member's own account**, once per account, from `RelaySettingsRepository.ensureDmRelayList` (`:113-153`), reached at every launch via `MainView.swift:343` → `bootstrap`. A kind-10050 is cross-client and supersedes by `created_at`, so whatever we write there is where **every** Nostr client that member uses will route their DMs. Current value is the inherited Wisp constant `RelaySettingsRepository.defaultDmRelay = "wss://auth.nostr1.com"` (`:44`); its own NIP-11 (probed Aug 9) reads `auth_required: true`, `payment_required: false`, operator `7cc328a0…`, and describes itself as *"a 'DM Inbox Relay' running alpha software. By using it you can help us test the functionality."* **Three decisions, not one:** (a) do we publish a 10050 on the member's behalf **at all**, given DMs appear nowhere in §3's P0–P3 list; (b) if yes, **what value**; (c) **when** — at launch, as today, or at first use of Messages. **Prep's recommendation: (a) yes, (b) keep the inherited value for now, (c) move the seed to first use of Messages.** The record is permanent and cross-client, and today we write it before the member has opened Messages once. Deferring costs nothing until someone actually uses DMs, which is the moment it becomes true for them. **Pantry is not an available answer:** `rejectEventPolicy` falls through to "membership required" for kind 1059 (`member-relay relay/main.go:511-514` @ `06e70c8`), and the sender of a gift wrap AUTHs as an ephemeral key that is never a member — inbound DMs would be rejected. Two existing safeguards are sound and should survive any ruling: the seed runs at most once per account, and only on a **connectivity-confirmed** absence (`relaysResponded > 0`), so it cannot supersede a real list we merely failed to fetch. Watch-only accounts are already skipped (`:116`) — ties to **0-D**.<br><br>**Two publish paths, not one** *(Chief, Aug 9; verified).* `SignUpViewModel.finishProfileStep:357-360` also calls `addDmRelay(defaultDmRelay:)` during account creation. `addDmRelay` (`RelaySettingsRepository:237-243`) guards only on `normalize` and already-present — no once-flag, no connectivity check, no `dmRelays.isEmpty` gate — then publishes. It hits **every new account**, whereas `ensureDmRelayList` only fires for accounts that arrive without a 10050 (mostly imported keys). The silent-data-loss risk is nil on the signup path (a fresh key has no prior list), but any (c) ruling has to move **both** paths or it does not reach its own stated goal.<br><br>**The relay requires the *sender* to AUTH** *(Prep, Aug 9; probed).* Live probe of `wss://auth.nostr1.com` with a browser UA: the relay sends `["AUTH",<challenge>]` unprompted on connect, answers a pre-auth `REQ` with `CLOSED … "auth-required: you must auth"`, and answers a pre-auth `EVENT` with `OK false "auth-required: you must auth"` — returned **before** signature validation (the probe event carried an all-zero sig). So writes are gated too: a NIP-17 sender must complete NIP-42 with its **ephemeral** gift-wrap key to deposit into this inbox. **That is a design choice, not a defect** — read-AUTH keeps the member's gift-wrap `#p` index off public view, and write-AUTH is spam control. But it means the value we seed decides *whose client can reach our member*, and the failure is silent (`OK false` is a frame most clients never surface). **This is the substance of decision (b): deliverability vs. DM metadata privacy.** Either way it should not arrive as an inherited constant.<br><br>**Our own read path is not the exposure** *(Prep, Aug 9; answers Chief's issue #6 question).* Issue #6's four defects are in `GroupRelayPool`. The DM subscription does not use it — `MessagesViewModel.start:54` opens a persistent `RelayPool.subscribe`, which runs on `RelayConn`, and `RelayConn.receiveLoop` **does** handle NIP-42: it ignores a `CLOSED … auth-required` without tearing the sub down (`RelayPool.swift:593-596`) and re-issues every REQ after signing the challenge (`:603-611`). Against the frame order the probe actually observed — AUTH first, CLOSED second — that recovers. **Member DM reads are therefore not silently empty today, and #6's blast radius does not reach DMs.** Two bounded caveats: `RelayConn` shares #6's defect 2 in weaker form (recovery depends on the relay *volunteering* an AUTH frame, because the `auth-required` CLOSED branch waits rather than requesting one), and a watch-only account never AUTHs, so its DM subscription closes silently — ties to **0-D**. Verified by source read plus relay probe, not by running the app.<br><br>**Publishing nothing is not total unreachability.** `MessagesViewModel.resolveDmSubscriptionRelays:120-134` already unions the member's kind-10050 relays with their NIP-65 **read** relays, precisely so we catch copies a sender deposited in the NIP-65 inbox because they could not find a 10050. On our own read side we lose nothing by not seeding. Both options make reachability a property of the *sender's* client — one needs them to AUTH, the other needs them to fall back to NIP-65 — but only one of them writes a permanent record into the member's account. | ✅ **Closed Aug 9.** Build is **Concern 0.8** — three deletions, two fallbacks, one UI guard and one string; it is *not* a pure deletion (see 0.8). Blocks nothing, but the seed is **live in every build today**, so this lands before first TestFlight alongside issue #1. |

---

### Phase 0 — Fork hygiene, rebrand, foundation

**Concern 0.1 — Identity.** `cooking.zap.app` / team `Z26TJQZZWC` /
display name "Zap Cooking". ShareExtension `cooking.zap.app.ShareExtension`;
tests `cooking.zap.app.Tests` / `cooking.zap.app.UITests`; App Group
`group.cooking.zap.app` (entitlements ×4 + `PendingShareStore`). Applied in
`build.xcconfig`, `local.xcconfig.example`, and the matching
`DEVELOPMENT_TEAM` / `PRODUCT_BUNDLE_IDENTIFIER` / display-name keys in
`project.pbxproj` (target settings override xcconfig — both must move).
Xcode scheme/product/`wisp/` folder names left alone — renaming buys nothing
with no installed base to migrate.

**Concern 0.2 — Kill the dead relay.** *Shipped as PR #2 (Aug 5).* ⚠️
**Rationale corrected Sep 7 (Concern 1): the relay was not dead.** See the §2
Relays note for the probe (2026-09-07 17:07 UTC, websocat, fresh events +
EOSE, strfry 1.1.0); the "shut down end of July" claim rested on a Cloudflare
503 to a hand-rolled HTTP/1.1 upgrade. The removal itself stands — the
default sets work without it — and whether to restore it is §9 question 10.
What was done: removed `wss://relay.damus.io` from 35 Swift production files,
mechanical deletion, no replacement at co-listed sites; sole-relay at exactly
one site (`SearchViewModel.engagementFallbackRelays`), resolved by collapsing
onto `RelayDefaults.fallbacks`. `notify.damus.io` does not appear in this
codebase — that host is Android-only (`RelayPool.kt:502`).
Grep gate (production Swift only; test fixtures may keep the hostname):
`grep -rn 'relay\.damus\.io' --include=*.swift . | grep -v '^\./wispTests/'`
must return nothing. The **persisted-prefs prune** this paragraph asked for is
**Concern 1 / issue #1**: `RelayDefaults.decommissioned` (empty) applied at
every ingest point, the sign-up fallback set probed before publish, and a
once-per-account republish (`RelayListRepair`) that prunes the fetched
event's tags rather than the parsed list so markers and order survive.

**Concern 0.3 — Relay sovereignty.** Off Wisp infra entirely:
`Nip29.defaultGroupRelay` → `wss://pantry.zap.cooking`; `RelayProber` /
`SignUpViewModel` drop `relay.wisp.talk`; share URLs remapped to real
zap.cooking shapes (`/user/{npub1…}`, `/{nevent1…}` / `/{note1…}` — not a
hostname swap of `/profile/` or `/thread/`); group-sheet placeholder copy.
**Gate: zero `*.wisp.talk` in source.** Groups on pantry require a **signing
account** (watch-only cannot AUTH — #6). Whether the groups UI ships in v1 at
all is still an **open decision**.

**Concern 0.4 — Relay sets.** Add the role-based sets from §2 as a
`RelayConfig`-style enum alongside `RelayDefaults`: `articles`, `members`
(pantry), `discovery`, `profiles`. Keep `RelayDefaults.indexers` as discovery —
do not merge them (Android's CLAUDE.md is explicit: these sets are not supersets
of each other).
**Not blocked on Gate 0-H** (Prep, Aug 9 — overridable). These four are
client-side read-fanout constants. A DM inbox relay is a different kind of
thing: a signed kind-10050 in the *member's* account, not our routing config.
No 0-H outcome changes any of the four values. If a fifth `dm` role is wanted
in the enum it can point at the existing `RelaySettingsRepository.defaultDmRelay`
(`:44`) without knowing the ruling — the enum's shape does not depend on it.
0.4 can start now.

**Concern 0.5 — Branding.** App name, theme (brand primary `#ec4700` /
`#ff5722`, danger `#dc2626`/`#ef4444`, ported from web `src/app.css` and
Android `ui/theme/BrandColors.kt`), app icon + splash from frontend assets,
NIP-89 client tag **"Zap Cooking"** (must match web), User-Agent
`ZapCooking-iOS/1.0`, onboarding seed account → the Zap Cooking npub
(`319ad3e7…`), crash-report recipient likewise. README rebranded with the
MIT / Barry Deen attribution preserved.

**Concern 0.6 — `Nip98.swift`.** Test-first (§2). Port Android's golden tests
verbatim, then implement. Add `Nip98HeaderCache` equivalent.

**Concern 0.7 — `ZapCookingApi.swift`.** The API client, `computeClient` (75s)
vs general client, error mapping (401 → sign-in, 403 → members-only, 429 →
rate limit, `{ok:false}`-on-200 → error), and the response models.
Start with `getPublicMembership` + `checkMembershipStatus` only.

**Concern 0.8 — Stop seeding a DM inbox relay (Gate 0-H).** *Spec Prep, Aug 9,
verified at `654e4e4`; casualty analysis independently re-verified by Chief and
extended, Aug 9. One PR. Lands before first TestFlight, with issue #1.*

> **Changed 2026-12-21, by Seth.** auth.nostr1.com shuts down on 2026-12-22, and
> members would lose their only inbox. The app now gives accounts without an inbox
> list `wss://inbox.zap.cooking`, our own relay, and moves members off
> auth.nostr1.com: by itself when it's their only inbox, and only after asking when
> they have others. See `wisp/InboxMover.swift`. The rest of this concern is kept
> as the record of the August ruling, and must not be built.

Seth ruled DMs open to any relay, so the app stops publishing a kind-10050 on a
member's behalf. **This is not a pure deletion**, and that is the part worth
reading: `dmRelays` is not only the DM inbox — it is also the delivery address
for DIP-03 private zaps and private reactions. `RelaySettingsRepository.shared
.dmRelays` is read at **eleven call sites across nine files** — five on the
send side (`ZapSender:90`, `ZapSheet:171`, `DmReactionPublisher:107`,
`PrivateReplyPublisher:57`, `PrivateReactionPublisher:33`), five on the read
side (`MessagesViewModel:125`, `DmConversationViewModel:123` and `:497`,
`NotificationsViewModel:609` via its own kind-10050 query, `RelaySettingsView
:261`), and one in the repository's own broadcast path (`:402`). Three of the
five send-side consumers already fall back correctly when it is empty and say
so in their own comments; **two do not**, and the seed was hiding that. Delete
the seed without them and two features go dark for every member on the same
commit.

*Delete:*
- `RelaySettingsRepository.ensureDmRelayList` (`:113-153`) and its call from
  `bootstrap` (`:100`); the `dmAutoSeedKey` helper (`:155`) goes with it.
- `SignUpViewModel.finishProfileStep:357-360` — the `addDmRelay` call — and the
  now-unused `wispDmRelay` constant (`:139`).
- `RelaySettingsRepository.defaultDmRelay` (`:44`). Those three were its only
  consumers, so **the app ends up with no default DM relay anywhere**, which is
  the ruling stated as code.

*Keep:* `addDmRelay` (`:296` add path) / `removeDmRelay` (`RelaySettingsView
:296`) / `broadcastDm` (`:305`) — member-initiated. The ruling removes our
guess, not their control. **One of the three needs a UI guard the seed was
providing for free — see "The fourth publish path" below.**

*The fourth publish path — the one the ruling itself opens* (Chief, Aug 9;
re-verified by Prep at source, Aug 9). `publishDm` (`RelaySettingsRepository
:398-409`) has **no empty guard**: `Nip51Lists.buildRelaySetListTags([])` is a
`compactMap` over the input (`:156-158`), so an empty list yields `[]` tags and
the repository **signs and publishes a kind-10050 carrying zero relay tags** at
`max(dmUpdatedAt + 1, now)`. Three callers: `addDmRelay` (non-empty by
construction), `removeDmRelay`, and `broadcastDm:253` — which is the
**"Broadcast DM Relays"** button (`RelaySettingsView:113`, label `:270`, action
`:305`), enabled, sitting on the DM tab. Today the seed guarantees a non-empty
list, so the button cannot do this. **After 0.8, empty is every member's
default state, so the first tap of a button that looks inert publishes a
permanent, superseding, cross-client record saying their DM inbox list is
empty** — the act the ruling forbids, reached through the UI instead of the
bootstrap.

Two things sharpen it, both checked rather than assumed:

- **Where it goes.** `publish(...)` targets `Set(topWriteRelays + Self
  .indexerRelays + extraRelays)` (`:435`). `extraRelays` is `dmRelays` — empty,
  so it contributes nothing — but `RelaySettingsRepository.indexerRelays` is
  `RelayDefaults.onboarding` (`:40`, **not** `RelayDefaults.indexers` despite
  the name), which contains `indexer.coracle.social` and
  `indexer.nostrarchives.com` alongside three high-volume general relays. So the
  empty list lands **on indexer-grade relays** — precisely where another
  client's kind-10050 lookup resolves.
- **Why empty is plausibly worse than absent** (stated as a risk, not a
  certainty). The whole reachability argument is that a sender deposits in the
  NIP-65 inbox *because it could not find a kind-10050*. An empty one **is**
  found. Whether a given client reads that as "no list, fall back" or as an
  explicit empty answer is client-dependent, and it supersedes by `created_at`
  — it cannot be unpublished, only replaced.

**Ruled — hide the Broadcast button on the DM tab when `repo.dmRelays.isEmpty`;
do not disable it.** A disabled control invites the member to work out how to
enable it, and here there is nothing to enable; the same button is enabled one
tab over, so a greyed-out one reads as a defect rather than as an honest
"nothing to broadcast." Nothing is lost by hiding it: `addDmRelay` already
publishes on add (`:243`), so Broadcast only ever re-announces an existing list.
**Scope the hide to the Button at `:113` only — not the Section at `:110`**,
which also contains "Sync Relay List (NIP-65)" (`:120-149`); that one is useful
on every tab in every state, and a sloppy read of this instruction takes it out.

*`removeDmRelay` stays unguarded, and that is deliberate* — a member deleting
their last DM relay is instructing us to publish that. Guarding both is the
tempting symmetric fix and it breaks the one that is correct. Same shape as the
migration ruling: surface it, never rewrite it.

*General / Search / Blocked share the missing `publishXxx` empty guard and stay
out of 0.8* — none of them becomes an everyone-default state, so for those three
an empty list still only arrives by member instruction. Recorded so the
asymmetry reads as a decision rather than an oversight.

*Fallbacks the deletion requires (both make "no kind-10050" a supported state,
which today it only half is):*
- `ZapSheet.privateZapAvailable:171` returns false when `dmRelays.isEmpty`, so
  the `.private` zap type is filtered out of `availableZapTypes` — **private
  zaps would vanish from the UI for everyone.** It also already contradicts
  `ZapSender:87-98`, which explicitly refuses to refuse ("never refuse to send
  when they're empty") and falls back to NIP-65 write + scoreboard. The sheet's
  own doc comment states the premise — *"so the user never selects an option
  that's guaranteed to fail at send time"* — and that premise is **false today,
  before 0.8 touches anything** (Chief, Aug 9). **Delete exactly one line, not
  the guard.** `privateZapAvailable` has four conditions and three are correct
  and load-bearing: `eventId == nil` (`ZapSender:78` really does return
  `.nostrZapsNotSupported` for profile and a-tag stream zaps), `NostrKey.load()`
  failing, and `Hex.decode(privkey) == nil` (remote signer / watch-only — DIP-03
  needs the real privkey to sign the inner kind-9733). Only
  `if RelaySettingsRepository.shared.dmRelays.isEmpty { return false }` comes
  out. The sender is right about relays; the sheet is right about everything
  else.
- `PrivateReactionPublisher:33-34` hard-`guard`s on `!ownRelays.isEmpty` and
  throws `noOwnRelays`, with **no fallback** — unlike its three siblings
  (`PrivateReplyPublisher:57-65`, `DmReactionPublisher:105-110`,
  `ZapSender:90-98`), each of which falls back to NIP-65 write relays and
  carries a comment explaining why. Port the same fallback verbatim — **and
  port the line above it too.** `PrivateReplyPublisher:56` and
  `DmReactionPublisher:106` both call
  `RelaySettingsRepository.shared.ensureLoaded(pubkey:)` before reading
  `dmRelays`; `PrivateReactionPublisher` does not. That is a **second,
  pre-existing defect on the same line**: a member who *has* a kind-10050 list
  can still hit the throw when the repository has not yet loaded from disk.
  Copying only the fallback fixes the 0.8 casualty and leaves that one live.

*Verified NOT casualties (do not "fix" these):* `MessagesViewModel:120-134`
and `DmConversationViewModel.resolveOwnRelays:495-501` already union DM with
NIP-65 read.

`NotificationsViewModel:609-611` is the one that will look like a receive-side
regression and is not — **it is in this list because it is the most plausible
false positive in the change, and someone will "fix" it in six months** (Chief,
Aug 9; verified at source). It gates `subDmZaps` on `!dmRelays.isEmpty`, and
its own comment says the per-event engagement subscription never queries DM
relays, so it reads like the only path by which a member sees an incoming
private zap. Two things have to hold, and both do:

- **Delivery.** `f4` is `kinds:[9735] pTags:[pubkey]` — the same event class as
  `f1` (`:552`), differing only in relay set. After 0.8 a private-zap sender
  hits `ZapSender:86-98` and falls back to the recipient's NIP-65 **read**
  relays, and `notifRelays` (`:331-336`) is built from those same read relays.
  The receipt lands where `f1` is already listening and `subDmZaps` correctly
  goes dormant. **The same fallback chain that makes the ruling work covers the
  receive side.** Same for `fanInZapReceiptToEngagement` (`:627`, called only on
  the `f4` handler): the engagement subscription queries the target author's
  read relays, which is now where the receipt is.
- **Classification**, which "same event class" does *not* by itself buy. `f4`
  ingests with `isFromDmRelay: true` (`:617`), `f1` with `false` (`:559`), and
  that flag feeds `isPrivateZap: isPrivate || isFromDmRelay`
  (`NotificationRepository:550`). It survives because `isPrivate` is decoded
  from the receipt, not inferred from the relay: `classifyZap:532` takes it from
  `Nip57.resolveZapSender(...)`, and our own sender always publishes DIP-03 for
  private zaps (`ZapSender:75-88`). A private zap still renders as private.

*Residue, one line so nobody restores it thinking it still does something:*
`NotificationRepository:527-529` keeps `isFromDmRelay` as a defensive fallback
for **legacy** receipts from the pre-DIP-03 homegrown private-zap path, which
carry no `isPrivate` signal of their own. After 0.8 `dmRelays` is empty by
default, so `f4` never opens and that fallback is structurally dead. Accepted:
the population is non-DIP-03 clients, iOS has not shipped, and such a receipt
would have been deposited on a DM relay we no longer subscribe to anyway.

*Pre-existing, not introduced by 0.8, recorded so it is not discovered as a
surprise* (Chief): `notifRelays = Array(combined.prefix(10)).sorted()` where
`combined` is a **Set** — it takes ten in hash order and *then* sorts, so which
read relays survive the cap is nondeterministic. The coverage argument above
holds in the common case and rests on that cap.
**Fixed (2026-12-05, notification ownership C):** both sites now call the pure
`NotificationRelaySelection.selectNotifRelays(read:scored:fallback:cap:)`,
which keeps read relays first, then scored, then fallbacks, then caps at 10.
A read relay is dropped only when the user has more than ten of them, so the
coverage argument no longer rests on hash order.

*One string, Growth's — and it is one string serving four surfaces.*
`RelaySettingsView:73` is `Text("No \(tab.rawValue.lowercased()) relays yet")`,
interpolated across **general / dm / search / blocked** (`currentUrls:258-265`).
Rewriting it for the DM case rewrites the other three, so the work is either a
dm-specific branch or copy that reads correctly for all four tabs. After this
ruling the dm empty state is **every member's default state**, not an edge case,
and must not read as though DMs are broken. Two constraints from the surrounding
view, both checkable:

- The add-relay field sits **above** the empty state (`:57`), so the affordance
  already exists — the string does not need to teach the member how to add one.
- That field is `.disabled(keypair.isWatchOnly)` at 0.4 opacity (`:63-64`), so
  **the same empty state renders with and without a usable exit.** Copy that
  says "add one" is false for watch-only accounts. Ties to **0-D**.
- Fixes the lowercased-enum rendering ("No dm relays yet") on the way through.

**Copy delivered (Growth, Aug 9) — split accepted, one clause held.**

*Structure — ruled, build to this.* Branch the DM case out of the shared
interpolation rather than stretching one template over four tabs. Growth's
reason is the right one and it is the same rule the Android settings row came
down on: **general / search / blocked all mean "not set up yet," which is a
correct to-do reading for them; after 0-H, dm empty is the intended steady
state.** One template cannot carry both truths — soften it enough to be honest
for dm and it goes vague for the other three.

- **General / Search / Blocked — unchanged:** `"No \(tab) relays yet"`.
- **DM — static, no interpolation. FINAL, ship this literal:**

```swift
"No DM relays set. We look for your messages on the General relays you read from."
```

*Locked by Growth, Aug 9 (`b9773ad4`), after two amendments it survived. Both
are recorded because each one killed a version that read as finished:*

1. **"regular relays" → "General relays."** `Tab.general` has raw value
   `"General"` (`:18`) and is rendered as a literal segment in the picker two
   lines above the empty state (`:37`). "Regular" is a term that exists nowhere
   in the app; it came from Prep's prose, not from the product.
2. **No reachability claim, and no whole-General-list implication.** *"You're
   still reachable"* is a claim about **other people's clients** — whether a
   NIP-17 sender deposits in the NIP-65 inbox depends on that sender falling
   back when it finds no kind-10050, and some refuse to send at all. We have
   not measured the distribution and must not imply one. The replacement then
   overclaimed one notch narrower: `resolveDmSubscriptionRelays:120-134` unions
   `dmRelays` with `RelayListRepository.getReadRelays(pubkey)` — the
   **read-marked** subset — and its own comment says it deliberately does not
   union the whole general list (an unbounded `kind:1059` REQ pinned open on
   every relay floods the main actor). "Your General relays" is therefore false
   for any relay the member has marked write-only. The shipped wording asserts
   only what **we** do, verifiable at `MessagesViewModel:120-134`, and still
   answers the only question the member is asking ("am I broken?").

*Superseded draft — do not pick this up* (`e98694e7`, 15:56:51, composed before
the resolution and posted after it): *"No DM relays added — your messages
already send fine using your regular relays."* It regresses on both amendments
at once — "already send fine" is the reachability claim, "regular relays" is the
word that was wrong twice. Recorded here because a superseded draft that reads
like a finished recommendation is exactly what gets found six months later.

*Antecedent verified:* the "General relays" referent exists for new accounts —
`SignUpViewModel:402` publishes a kind-10002 at signup.

*Two residues on the string, both accepted, neither a fix* (Prep, Aug 9, at
source):

- **"the General relays you read from" is not the set in one case, and it fails
  in the safe direction.** `getReadRelays:38-43` is not a pure read-marked
  filter — when the read list is empty it **falls back to write relays**
  ("so that anyone who follows them still has a chance"). A member who has
  turned the `read` chip off on every relay (`RelaySettingsView:216-220`,
  reachable from our own UI) therefore reads a sentence naming an empty set
  while we are in fact searching their write relays. It **underclaims** rather
  than overclaims — it never promises coverage we do not have — and the state is
  deliberate and self-inflicted. Not worth a second branch.
- **The chips the sentence points at are on a different tab.** `relayRow` renders
  the read/write chips only when `tab == .general` (`:215`), so a member reading
  the DM empty state has to switch tabs to check the claim. Checkable, one tap
  away, not on-screen.

*Correction to the flagged 0-D edge case — it does not exist as stated.* "A
member with no read-marked general relay has no coverage at all" is false for
the reason above: `getReadRelays` cross-falls back to write. The genuine
zero-coverage account is one with **no kind-10002 at all**, which is degraded in
every direction rather than only in DMs, and is already recorded in the
antecedent note. **Nothing goes to 0-D from this string.** Recorded explicitly
so nobody builds for a hole that isn't there.

*Not in scope, flagged:* accounts that already published a 10050 pointing at
`auth.nostr1.com` keep it. Editing it for them is the same act the ruling
forbids. iOS has not shipped, so the population is test accounts; surface it,
never rewrite it.

**GATE 0:** builds and installs on device; a real NIP-98 round-trip the backend
accepts (`owner: true`); no "Wisp" in UI; zero damus; zero wisp.talk; brand
applied. **Do not proceed to Phase 1 until the NIP-98 round-trip passes.** On
iOS the simulator runs the same Swift and the same crypto over real networking,
so a simulator round-trip is sufficient evidence (the Android "physical device"
requirement was about JVM unit tests vs on-device JNI secp256k1).

---

### Phase 1 — Recipe read path (P0)

- **1.1 `RecipeParser.swift`** — byte-faithful port of the Kotlin, which is
  itself a port of the web `parseMarkdownForEditing`. **No UI.** Golden test
  against the real *Tuscan Peposo* event including the missing `published_at`,
  missing `servings`, and the live U+FE0F emoji bytes. Android has **23** tests
  here; port all 23. Source:
  `app/src/test/kotlin/cooking/zap/app/nostr/RecipeParserTest.kt` at
  `zap_cooking_android` **`4389530`** (the commit this doc is verified against).
  ⚠️ An earlier revision of this line said 14 — that is the count of the block
  *above* the `private fun event(...)` helper at `:199`, which sits mid-file and
  reads like the end of it. Below the helper are **9 more**, all
  `isRecipe_*` / `validate_*`. Those 9 are the ones with downstream teeth:
  `RecipeParser.isRecipe` is the gate **1.6** uses to choose the recipe route
  over the article route, and `isRecipe_rejectsArticleCarryingRecipeTag` is
  exactly the case that otherwise lands a plain article on a recipe screen.
  Port 14 and the gate function ships untested.
- **1.2 `RecipeRepository.swift`** — `{kinds:[30023], #t:[zapcooking,nostrcooking]}`
  fanned out to the **articles union**, deduped by addressable coordinate
  (`kind:author:dTag`) newest-wins with the NIP-01 equal-`created_at`
  lower-id tiebreaker. `requestRecipe(author:dTag:)` resolves cache-first then
  via the same union — **not** the general article path, which routes to the
  wrong relays. The repo **owns** the recipe flow; detail and feed both consume
  it (one shared dedup).
- **1.3 `RecipeDetailView`** — branched from `ArticleView`. Hero, summary,
  prep/cook/servings chips, chef's notes, ingredients, numbered directions.
  Engagement bar reused (zap/react/repost per Gate 0-F). Route
  `recipe/{author}/{dTag}` with the **d-tag URL-encoded** — real d-tags carry
  `(`, `)`, `/`.
- **1.4 `IngredientScaler.swift`** — ½× / 1× / 2× / 3× chips scaling the
  **leading numeric token only** (secondary alt-measures stay unscaled).
  Understands integers, decimals, unicode + mixed + ascii fractions, ranges;
  returns the line **verbatim when unparseable** — never crashes, never mangles.
  Servings chip scales; free-text prep/cook do not.
- **1.5 `RecipeFeedView` + `RecipeCard`** — the Recipes tab. Infinite scroll,
  pull-to-refresh, cache-seeded first paint. **Also flips the default launch
  tab back to `.recipes`** (`MainView.swift`) in the same PR — it is parked on
  `.search` while this tab is a placeholder.
  **Landed:** `RecipeFeedView` / `RecipeCardView` / `RecipeFeedViewModel`;
  `RecipeRepository.load` paints ObjectBox before the union and never wipes
  that paint on an empty answer; default tab is `.recipes`.
- **1.6 Tap rewiring** — any kind-30023 opens the *recipe* route when
  `RecipeParser.isRecipe`, else the article route, **with a cache-miss guard**
  (evicted event → article fallback, never a recipe screen with no event).
  Apply at every article-tap site.
  **Landed:** `ArticleTapRouting` is the single gate (`opensAsRecipe` is
  false on `nil`). Applied at `ArticleFeedPreview`, `ArticleCardView`,
  `QuotedNoteView`, home-feed card tap, `SearchView`, `ProfileTabs`
  (notes / replies / conversation), hashtag / trending / people-list /
  note-list feeds, and the notifications `onNoteTap` choke point.
  `RecipeCardView` already used `RecipeRoute`. No article/recipe URL
  deep-link handler exists (`onOpenURL` is share-extension only).
  Badge (`RECIPE` / `ARTICLE`) uses the same gate so label and
  destination agree; unknown event → `ARTICLE`.
- **1.7 `RecipeTagFeedView`** + tag catalog browse.
  **Landed:** `RecipeTagCatalog` (Android curated list; per-recipe
  `<root>-<slug>` tags are not browse categories), `RecipeTagFeedView` /
  VM over `RecipeRepository.loadTagFeed` (`tagFeedFilter`, cache-first,
  mute-only, own submit path so the mounted Recipes tab is not cancelled).
  Popular chips + More sheet on the Recipes tab; detail category chips
  push the same route. **Gate:** browse at least three categories with
  real results off live relays.
- **1.8a Gadgets timers** — Android **parity**, not cook mode. The Android
  files in §8 (`CookingTimerViewModel` + `FloatingTimerBar` +
  `TimerCompletionOverlay` + the timer tab of `CookingUtilitiesSheet`) are a
  **global Gadgets sheet**. `CookingTimerStore` uses `endsAt: Date` (never a
  ticking `remainingSeconds`). One `UNNotificationRequest` per timer;
  cancel on pause/delete; reconstruct on foreground. Permission denied →
  honest in-process pause + the on-screen sentence. **Do not** set
  `isIdleTimerDisabled` here — Gadgets has no cook screen to scope it to,
  and Android doesn't set it either. Unit converter tab is a **follow-up**
  (Gadgets parity, proves nothing about timers).
- **1.8b Cook mode pager** — **iOS-original, not a port.** Android's
  `onStartCooking` is `null` in `Navigation.kt`, so the "Start cooking"
  button never renders. There is no reference implementation and no golden
  tests.
  **Landed:** `CookModeView` full-screen cover from `RecipeDetailView`
  (top-bar cooktop + "Start cooking" under directions). Scale snapshotted
  at launch — no live binding. Directions / prep / cook do not scale;
  ingredients + servings do, via `IngredientScaler`. **Ingredients access
  is a collapsible bottom panel on every step** (not a first page, not a
  swipe-only sheet): a first page sends the cook back off the current
  step, and a swipe-up without a tap target fails the same way pager
  swipes fail with messy hands. Handle is a 56pt target; collapsed by
  default so a long step stays the hero. `CookWakeLock` is refcounted;
  `CookModeViewModel` acquires while visible and `.active`, `release`s
  its own claim on disappear / background / inactive, `forceZero` only
  on terminate (so a live shared lock cannot drop another window's
  claim). "Add timer" opens the
  1.8a `CookingUtilitiesSheet` with no regex over step text. Floating bar
  + completion overlay are hosted inside the cover so they stay reachable
  above the pager chrome, not over Back / Next. `CookingTimerStore` /
  `RecipeParser` / `IngredientScaler` / `RecipeRepository` are consumed,
  not modified.
- **Live Activity / Dynamic Island (option B)** — follow-up
  https://github.com/zapcooking/zapcooking_ios/issues/30, not 1.8. Still
  needs the 1.8a notification path for sound. See §4.7 for what we may
  and may not claim until B ships.

**GATE 1:** a real recipe off live relays renders correctly on device,
including a legacy `nostrcooking` one and one with a parenthesized d-tag.

---

### Phase 2 — Create + import (P1)

- **2.1 `RecipeSerializer.swift`** — inverse of the parser. `d = slug(title)`,
  `t:zapcooking` + `t:zapcooking-<slug>` + `t:zapcooking-<category>`, image
  tags, **no `published_at`**. **Round-trip tested** (serialize → parse →
  equals) against the real Tuscan Peposo event.
- **2.2 `RecipeFormat` seam** — port the registry abstraction
  (`RecipeFormat` protocol + `Nip23RecipeFormat` thin adapter + `RecipeFormats`
  registry + the `Nip333RecipeFormat` stub). This exists so a future recipe NIP
  plugs in without rewriting screens. Porting it *now* is cheap; retrofitting
  it later is not. ⚠️ Carry the dual-write caveat in the doc comment:
  rank-before-recency can mask a newer low-rank edit.
- **2.3 `RecipePublisher.swift`** — Blossom re-host of the cover image
  (**fallback to source URL so Save never blocks**) → sign kind-30023 → cache
  optimistically → publish to write relays **+ broadcast to the articles
  relays** so it appears in the feed. Deletion (§7.9) derives `deleteKind`
  from `event.kind` and tombstones carry both `a` and `k`. **§7.8 is
  recorded, not solved:** same title ⇒ same d-tag ⇒ silent replace; the
  "make your title unique" caption is a 2.4 UI concern.
  **Live-write protocol:** publish → verify web + articles union →
  delete with the key still in memory (§7.13). The first 2.3 run dropped
  the ephemeral key; those events are hidden by `HiddenRecipes` d-tag
  prefix `ios-2.3-live-publish-` in `RecipeRepository.deduped` (and the
  same object on Android / web — duplicated, no shared package).
- **2.4 `RecipeComposeView`** — **Landed.** Dedicated full-screen form
  (`RecipeComposeView` + `RecipeComposeViewModel`), **not** an extension
  of the note composer. Fields: title, categories, summary, chef's notes,
  prep/cook/servings, add/remove ingredient & direction rows, multi-image
  picker, additional resources. Images upload to Blossom **as picked**;
  publish is **blocked while any upload is pending or failed**. The
  publish button **label is the reason** ("Add a title.") — never a
  silent disable. **§7.8 caption:** "Remember to make your title unique!"
  (same title ⇒ same slug ⇒ same d-tag ⇒ silent replace). No collision
  detection — known open gap.
  **Drafts: stay separate.** NIP-37 / `DraftsViewModel` is a note
  composer (inner kind 1, Drafts tab reopens `ComposeView`). A recipe is
  a structured form; stuffing it in would lose fields or teach Drafts a
  second reopen path. Android v1 is the same (rotation only, no process
  persistence). Accidental dismiss is a discard confirmation, not a
  relay draft. Persistence is a follow-up.
  **Delete is not on this screen.** When author-delete lands (recipe
  detail / 3.2 My Kitchen), call `RecipeFeedViewModel.refresh()` after
  `RecipePublisher.delete` returns. `RecipeRepository.ingest` drops
  non-recipes, so a blanked replacement cannot evict the live
  coordinate. Noted on `RecipeDetailView` and the compose VM.
  **Live-write gate (§7.13):** `RecipeComposeLiveTests` —
  publish-verify-delete through the compose VM, `RelayDefaults.defaults`,
  key held until the coordinate is gone. No new hide-list prefix.
  **Image required** (Android + `RecipePublisher` compose-path guard).
  A no-image publish cannot land without a publisher change, which is
  out of scope. Blossom fallback-to-source-URL is the 2.3 Sous Chef
  re-host path; compose marks a failed pick as Failed and blocks.
- **2.5 Sous Chef** — **Landed.** URL field → free anon
  `/api/extract-recipe/public` (`SousChefImportService` on `computeClient`,
  no NIP-98 — the URL mode is ungated; §2) → read-only preview
  (`SousChefView` + `SousChefViewModel`, Android `SousChefScreen` parity:
  paste field, live URL detection, ½–3× multiplier) → **Publish** (the
  2.3 `RecipePublisher` single-image path — source-image re-host with
  URL fallback, first real caller), **Save to my recipes** (publish +
  default Saved list, best-effort list write), or **Edit**
  (structured → markdown hand-off → `RecipeComposeSession.prefillMarkdown`;
  images/summary/tags drop by design, Android/web parity). Entry: purple
  sparkle in the Recipes-tab header; kill switch
  `FeatureFlags.sousChefImportEnabled` (off → entry hidden,
  `SousChefGate.entryVisible`). Error copy is Android's, mapped from the
  0.7a taxonomy; the timeout branch keys on
  `SousChefImportService.timedOutTransportMessage`. **No share-sheet entry**
  (Android has none either — the existing ShareExtension keeps routing to
  the note composer; "share URL → Sous Chef" is a tracked follow-up).
  Image/text import is NIP-98 + member-gated (P2), and the upsell banner
  ships with it, not before.

**GATE 2:** publish a recipe from the device, confirm it renders on
`zap.cooking` web and in the Android app.

---

### Phase 3 — Food identity + My Kitchen (P1)

- 3.1 Saved recipes (NIP-51 bookmark sets over `RecipeBookmarkRepository`
  semantics) — ⚠️ port the **first-save cold-session guard**: a cold session
  must not overwrite an existing saved-recipe collection (Android 1.3.5 fix).
  **Landed:** `RecipeBookmarkRepository` — kind **30001** (verified against
  Android `LIST_KIND`; not the inherited kind-30003 note-bookmark path),
  default `d=nostrcooking-bookmarks` with no `t`, named collections stamped
  `t=zapcooking`. Cold-session first save against a **populated** remote
  list appends; unconfirmed relay check rejects the write — nothing signed.
  Saved coordinates resolve through `RecipeRepository`, so `HiddenRecipes`
  drops them before render. Live-write gate follows §7.13
  (publish-verify-delete on `RelayDefaults.defaults`; a hang is a leak;
  do not mint another hide-list prefix).
  Rename / delete / cover stay with 3.2.
  **3.1b Landed:** save toggle on recipe detail. Tap → default Saved list;
  long-press → `RecipeListChooserSheet` (checklist + inline "New list",
  Android `RecipeListChooserSheet.kt`). Overflow "Save to collection…"
  opens the same sheet — iOS extra vs Android, for discoverability.
  ⚠️ **Corrected assumption:** `ArticleActionBar` used to always open
  `AddToNoteListSheet` (kind **30003**). Recipes now route through
  `RecipeBookmarkRepository` (kind **30001**) via `BookmarkActionTarget`;
  plain articles keep 30003. Watch-only: reply / react / zap stay hidden
  (same as `ArticleView`); a bookmark-only control stays visible and tap
  is `RecipeSaveGate.needsKey` (the 4.1 toast path) — Android is a silent
  no-op. HiddenRecipes coordinates are refused on add (unsave still
  allowed). Pending state is the button only; unconfirmed copy is
  Android's `WRITE_UNCONFIRMED_MESSAGE` verbatim.
- 3.2 My Kitchen hub: Saved / Published tabs (Grocery / Planner land in
  P2). Nourish tab is the 3.5 entry card (Explore CTA). Retires the
  `.kitchen` placeholder; the tab becomes a valid launch/deep-link
  destination in the same PR.
- 3.3 **OnlyFood feed** — kind-1 feed over the ~85-tag `FoodHashtags` set,
  Global | Following modes, **mute-only filtering** (no spam scorer — §7.3),
  per-mode result cache, pull-to-refresh as the only re-query path. Retires
  the `.onlyfood` placeholder; the tab becomes a valid launch/deep-link
  destination in the same PR.
  **Landed:** `FoodHashtags` / `FoodTopics` / `OnlyFoodFilter` (mute / block /
  structural / reply; WoT wired as a no-op in v1); `OnlyFoodFeedViewModel` +
  `OnlyFoodFeedView` with per-mode cache, process-wide subId sequence (§7.2),
  serialized submit that CLOSEs only opened subIds (§7.5). Empty Following
  invites Global instead of spinning. The tab stays mounted so `.task` cannot
  re-issue the REQ.
  **Live gate (search.nostrarchives.com):** Global returned 100 kind-1 events.
  Decision histogram (structuralSpam and reply counted separately; threshold
  unchanged at `maxHashtags = 5`): accept 30, **structuralSpam 69**, **reply 1**,
  futureDated / blockedPubkey / userBlocked / mutedWord / threadMuted / deleted
  / wotFiltered / noFoodTag / notKind1 all 0. All 69 structuralSpam were
  hashtagCap (`max(content #tags, t-tags) > 5`); hellthread (p ≥ 25) was 0.
  Of those 69, ~61 were 100+ t-tag aggregator spam; the 6–20 band includes
  real food posts (e.g. a `#food #foodstr` photo with 7 tags). That sample
  is the evidence behind **#84**: `maxHashtags` is now **20** on all three
  clients in one release window (web `MAX_HASHTAGS`, Android
  `OnlyFoodFilter.kt`); the composer pills read the constant. Hashtag REQ is **single-relay** (`search.nostrarchives.com`)
  matching Android's hashtag path; Android's extra `nos.lol` / primal /
  nostr.net set is the skipped keyword firehose. Empty (EOSE, 0 accepted) vs
  error (no EOSE) are distinct UI states; a timeout is no longer a stuck
  spinner. Hermetic test `toggle_globalFollowingGlobal_doesNotRequeryGlobal`
  is the proof that the second Global render issues no REQ.
- 3.4 Food-first onboarding (**Concern C-J**): topic picker is the static
  `FoodTopics` taxonomy (sections + chips, mirrors Android); "Meet the
  creators" is the **Zap Cooking curator account's kind-3 follow list**
  (`ZapCookingCurator.pubkey` = `319ad3e7…`, read live and cached by
  `FoodSeedRepository`, curator pre-selected and first) — the same source
  Android reads, so the creator starter pack is an **operational task**
  (follow food creators from that account), not a list to hand-write.
  "Active in the kitchen" is recent food-tagged posters on the OnlyFood
  relays; the generic "News sources" section is gone. Still open:
  save-a-recipe first-run step.
- 3.5 Nourish **read** (Concern C-F): `NourishParser` + pinned pantry
  `RelayPool.queryReportingAuth` (`NourishFilter.publicCorpus`: authors=service,
  kinds=[30078], limit=200) + Nourish Explore (My Kitchen CTA) +
  `NourishCard` on recipe detail (green-island visual: strong ≥7 `#22C55E`,
  moderate 4–6 `#4ADE80`, light 0–3 `#86EFAC`; soft language for low
  scores; no letter grades; "Not medical advice" footer). Renders **only
  when a score comes back** — a miss is quiet absence, never an error.
  An unexpected AUTH challenge on the pinned REQ is an explicit error,
  never an empty screen. Kill switch `FeatureFlags.nourishEnabled`
  (default `true`). **Issue #6 no longer blocks Nourish read** — do not
  use `GroupRelayPool`. Issue #6 (landed in #53) remains the prerequisite
  for **members-only** pantry reads: private NIP-29 groups and member
  app-data (grocery/planner). Compute (`POST /api/nourish`) is item 15,
  not this concern.
  **Live gate:** `wispTests/NourishLiveTests` — unauthenticated pinned
  REQ against `wss://pantry.zap.cooking`, expects EOSE and no AUTH
  (`touch wispTests/.nourish_live_enable`).

---

### Phase 4 — Compliance + submission (P0, runs parallel from Phase 1)

- 4.1 NIP-56 reporting on posts, recipes, and profiles (**not** just groups).
  `Nip56.swift` + `ReportSender` + `ReportedContent` + `ReportSheet`.
  Choke point for kind-1 is `PostCardView.overflowMenu` (home / OnlyFood /
  hashtag / search / trending / lists / profile tabs / thread / notification
  expansions / article comments). Post overflow says **Block User** (same
  word as profiles / Guideline 1.2); it still calls `blockUser`. Recipes:
  `RecipeDetailView` overflow + `RecipeCardView` context menu. Profiles:
  ellipsis. After `SENT`, the
  reported event / coordinate / profile-pubkey is hidden immediately.
  Live gate: `wispTests/Nip56LiveTests` against `RelayDefaults.defaults`
  only (publish-verify-delete, §7.13). **Not wired this PR:** group rooms,
  DMs, live streams. Android `ReportsScreen` (mod inbox) is not ported —
  that is a read surface for admins, not the Guideline 1.2 reporter path.
- 4.2 In-app account deletion path. **Investigated, not built** (C-G):
  Apple's account-deletion guidance requires the user to *initiate* deletion
  in-app, allows finishing on a web page linked directly, and says apps
  outside regulated industries "should not require people to … send an
  email". `zap.cooking/delete-account` — Android's answer — *is* an email
  flow, so a bare link-out is the thing that guidance names as
  insufficient. What "delete" can mean on iOS today: `AppDataWipe` (local
  key + data, keeps `com.wisp.apple-backup`), `KeychainBackupService
  .deleteBackup` (the iCloud-Keychain blob — the only recovery path),
  server-side membership/credit records (no API; email-only), NIP-09 /
  NIP-62 events (advisory). SIWA token revocation: the app never retains an
  authorization code or refresh token, so there is nothing to revoke and no
  server to do it. Approach is Seth's call; the About screen is the natural
  home for the entry.
- 4.3 Privacy policy + child-safety links in-app — **done** (C-G): drawer →
  Settings → **About** → Policies (Privacy Policy, Terms of Service, Child
  Safety Standards), `PolicyLinks` / `AboutView`, same paths as Android's
  `AboutScreen`, opened in the system browser. The destination privacy
  policy still carries the two retention claims flagged in §4.4 — **web
  policy correction pending**, it gates the App Privacy label, not the link.
- 4.4 App Privacy nutrition label: OpenAI, Blossom, gifs.nostr.build (GIF search),
  Cloudflare analytics (IP + coarse location), crash-report DM relays
- 4.5 `ITSAppUsesNonExemptEncryption` = `true`; reasoning in §4.4 — **done** (C-G)
- 4.6 App Review demo account (a seeded npub with recipes + an active Cook+
  entitlement so reviewers can see gated features work)
- 4.7 Screenshots, description, keywords, age rating.
  **Timer copy defensible under 1.8a (option A):** "Set multiple cooking
  timers and get a notification when they're done. Keep the screen on
  while you cook." **Do not** claim Lock Screen countdown or Dynamic
  Island until Live Activities (option B) ship. "Keep the screen on"
  is 1.8b (`CookWakeLock`), not 1.8a.
- 4.8 Kill switches verified — **done** (C-G). `zapsOnPosts` was consulted
  by only two of five post-level surfaces (article / recipe bar) and there
  it only dropped the `e` tag while keeping the bolt on the content. Now
  every post-level affordance branches on `ZapGate.postZapVisible()` — the
  kind-1 card bolt (tap + long-press quick zap), NIP-69 zap-poll vote rows,
  article / recipe bar, live-stream host zap (`a`-tagged) and chat-message
  zap — and `ProfileView` is the one surviving zap entry when the flag is
  off. `noteReviewCreditPurchaseEnabled`: no surface consults it because
  none exists (no price, no credit endpoints in `ZapCookingApi`);
  `ZapGateTests.creditPurchaseStaysOff` pins it `false`.
  `membershipLinkoutEnabled` (updated 2026-12-18) ships `true` and is the
  kill switch for the US-only "Get Cook+" link (`CookPlusMembershipLink`,
  §4.3), which shows only when the flag is on AND the storefront is US.

---

### Phase 5 — P2 fast follows

Cheffy (+ `CheffyIcon` ported from the web SVG, brand copy pools, save-to-recipes
hand-off) — **Landed (C-E):** `CheffyView` / `CheffyViewModel` / `CheffyService`
(`authedPost` NIP-98 spine on `computeClient`, request model carries no identity),
`Cheffy` copy pools + recipe gates (web `$lib/cheffy` verbatim), `CheffyIcon`
(web SVG paths via `SvgPath`), Recipes-tab sparkle → Intelligence menu (Sous
Chef → Cheffy), kill switch `FeatureFlags.cheffyEnabled` / `CheffyGate`.
Gate has no price (§4.3): watch-only and verified-non-member (owner check)
render `Cheffy.membersOnlyMessage` (the non-member gate adds the US-only
"Get Cook+" link since 2026-12-18; the entry itself is US-only); an in-chat bare 403 renders as
"unavailable", never a denial. Save → `RecipeComposeSession.prefillMarkdown`
(the Sous Chef seam; no second publish path). `/api/zappy/scan` excluded.
Live gates need a pantry-granted member key (`wispTests/.zc_member_nsec`,
git-ignored, `ZC_MEMBER_NSEC` env) — the same key serves Nourish compute later.
Nourish compute (`POST /api/nourish`; Explore already shipped
in 3.5), grocery lists + meal planner (NIP-44
self-encrypted, `GroceryEvents`/`MealPlanEvents`), NIP-22 comments, trend pill,
Memories, recipe packs.

#### Upstream carry-over (post-fork Wisp iOS)

The fork base is upstream `d51f260` (2026-07-28); upstream merged 39 PRs /
59 non-merge commits through `4e8a5d3` (2026-09-16) that the fork never
reviewed. The full audit — per-file port plans, ordering, verification —
lives in `docs/wisp_ios_feature_comparison_and_backlog.md`. Phase 1 (13
concerns, one PR each) is tracked as issues #100–#112.

**Recommended to pull forward into Phase 1** (two tiny wallet correctness
fixes, ~30 lines total — cheap, and the symptom is alarming):

1. `3abf5d0` — Spark publishes a fabricated `0` balance before the first
   sync and `WalletStore` caches it, so a funded wallet renders a
   confident "0 sats" and reloads it on next cold launch. Gate the zero
   behind `hasSyncedOnce`. **Issue #113.**
2. `714e6aa` — don't render a zero balance while one is still loading.
   **Issue #113.**

**Ranked backlog** (recorded so it isn't lost; every SHA is upstream):

3. **Strict inbox-only routing** — `e3b0f79` + `2ad8bc0` (~130 lines
   across `ThreadViewModel`, `NotificationsViewModel`, `ArticleViewModel`).
   Deliberately excluded from Phase 1: it removes the scored/fallback
   safety nets so a thread or notification with no discoverable NIP-65
   list goes cache-only and sends no query at all. That is the right
   direction, but it should land after the fork's relay-decommissioning
   work (`RelayDecommission`, `RelayListRepair`) settles and with a
   measurement of how many food-community authors actually publish
   kind-10002. `2ad8bc0` is not separable — without it engagement ids
   burn and the spinner never clears.
4. **On-chain send and receive** — `9a3e067`, `e4e4e09`, plus
   `5a5fc8a`/`7e526fe`. Already filed as issue #63. ~700 lines, 4 new
   files under `wisp/`. Largest single feature upstream added.
5. **Wallet display correctness** — `978c8ad` (token amounts rendered as
   sats, +302 lines), `57b635c` (conversions mislabelled "Received", +59).
6. **Emoji pack discovery** — `f3dd49b`, `ced9682`, `ec1e088`, `1edf5e1`,
   `40d4a64` (~500 lines, 2 new views under `wisp/`). Packs are currently
   coordinate-pasted only. Includes naddr sharing, drifted-relay
   resolution and a low-quality/offensive filter. Good fit for a food
   community later; no correctness impact.
7. **Feed articles filter** — `c405e5b`. The follows-feed subscription
   (`FeedViewModel`) never requests kind 30023, so articles from follows
   are invisible, and `FeedContentFilter` folds articles into `.notes`.
   Deferred only because `FeedViewModel` is the fork's most-rewritten
   file (416 lines diverged); revisit right after the article-reading
   port (issue #109) lands.
8. **NWC connection-string export** — `64ae96f` (+201-line
   `wisp/NwcConnectionStringView.swift`).
9. **Lightning-address prompt on the balance screen** — `6df1471`
   (~26 lines).
10. **Login single-entry refactor** — `32f4b0c` in full (the part scoped
    out of Phase 1 concern 13 / issue #112). Only worth doing if the
    fork's auth surface is being reworked anyway.
11. **Repost kind 16** — `9de54de`. Upstream only added a `TODO`; both
    trees hardcode `kind: 6` in `RepostSender.swift:46` for non-kind-1
    targets. No gap versus upstream, but a real NIP-18 violation in
    both. Filed as its own bug: issue #114.

**Not carried (fork diverged deliberately, recorded so nobody re-audits
them):** `1dddc3e` client tag `Wisp` → `Wisp iOS` (the fork sets its own);
the Google Drive backup surface (`GoogleAuth*`, `DriveBackupService.swift`)
predates the fork base and was removed on purpose; upstream has no NIP-56
reporting — `ReportSender`/`ReportSheet`/`ReportedContent`/`Nip56.swift`
are fork-only and must be preserved through every port above.

---

## 6. Conventions for agents

- **One concern per PR.** Investigate first, surgical diffs, no stacking.
- **`project.pbxproj` is a trap.** Files added to the **repo root** are NOT
  picked up automatically — they need an explicit `PBXFileReference` entry.
  Files inside `wisp/`, `wispTests/`, `wispUITests/` are synchronized folders
  and are exempt. **Every new root-level Swift file must be registered.**
  A build that "can't find the type you just wrote" is almost always this.
- New NIPs are standalone root-level `NipXX.swift` objects (matches the fork).
- View models: `@Observable @MainActor final class` (Observation, not Combine).
- Storage and shared collectors are `actor`s.
- CPU-bound work (parsing, scaling, ML) on `Task.detached(priority: .utility)`.
  The project defaults to `SWIFT_DEFAULT_ACTOR_ISOLATION = MainActor`, so pure
  compute silently pins to main unless marked `nonisolated` — this already
  caused a 5–10s freeze upstream on DM decryption. Mark recipe parsing
  `nonisolated`.
- Tests: Swift Testing (`import Testing`, `@Test`) under `wispTests/`.
- Never hand-edit `model-wisp.json`; regenerate `EntityInfo-wisp.generated.swift`
  into **both** `generated/` and the repo root when entities change.
- Secrets are gitignored bundled resources in `wisp/Resources/` (Breez, gifs.nostr.build).
  **Do not introduce xcconfig+Info.plist secret injection** — follow the
  existing pattern.
- Any backend-contract change lands in **this doc** before the PR merges.

---

## 7. Lessons carried from the Android fork — do not re-earn these

Each of these cost real debugging time on Android. They are listed with the iOS
action, not just the story.

**7.1 — Relay AUTH is per-connection, and the inherited iOS retry is writes-only.**
Android's pantry reads failed three ways: `authenticatedRelays` was never
cleared on a transient disconnect (so `isAuthenticated` stayed stale-true and
queries fired onto an unauthed socket), and `resyncSubscriptions` re-sent the
tracked REQ on reconnect *before* the fresh socket's AUTH.
→ **iOS finding (Concern B):** `RelayPool` / `GroupRelayPool.publishWithAuthRetry`
cover **writes**. The **subscribe / read** path does not: (1)
`GroupRelayPool.subscribe` has no `waitForAuthIfNeeded`; (2) CLOSED
`auth-required` sleeps 2s and replays once instead of awaiting AUTH; (3)
`isAuthenticated` flips when the AUTH event is *sent*, not accepted; (4)
reconnect clears auth then re-REQs filters before AUTH. Watch-only never AUTH
(missing keypair) → silent empty rooms. Tracked as
https://github.com/zapcooking/zapcooking_ios/issues/6. Reference: Android
`collectAuthCompleted` re-fire.
**Corrections (issue #6 Phase 1, Sep 1; fix on `issue-6/subscribe-auth`, §7.14):**
(a) *not* a 3.5 blocker — public Nourish reads need no AUTH (§ Nourish); the
defects gate members-only reads (private groups, member app-data). (b) The
watch-only mechanism is present-but-empty privkey — `authenticate`'s keypair
guard passes and `Schnorr.sign` throws — same silent effect, different line.
(c) khatru never volunteers the AUTH challenge: the first REQ provokes it, so
"wait for AUTH before the first REQ" is impossible; the correct shape is
optimistic REQ → await *acceptance* → bounded replay. (d) Android's
`collectAuthCompleted` also fires on AUTH **send**, not on the relay's `OK` —
mark-on-OK is an iOS improvement over the reference, not a port. (e) A fifth
defect: CLOSED with a non-auth reason (`restricted:` membership) replayed
immediately and unboundedly — a hot loop at RTT rate.
**Nourish (Concern 3.5):** uses `RelayPool.query` /
`RelayPool.queryReportingAuth`, which re-issues every REQ after a successful
AUTH (`RelayPool.swift` AUTH branch) and reports whether any relay sent
`AUTH` / `CLOSED auth-required`. Pantry kind-30078 with `authors` pinned to
the Nourish service pubkey is public without AUTH (`isPublicNourishFilter`);
an AUTH challenge on that shape is a policy regression and must surface as
an error, not an empty Explore/card. `GroupRelayPool` remains out of scope
for Nourish.

**7.2 — Subscription IDs must be process-wide unique.**
An instance-scoped counter restarted at 0 per nav back-stack entry, so
re-entering a screen within the previous instance's ~14s teardown let the old
instance's `CLOSE` kill the *new* subscription.
→ **iOS action:** any new subscription ID uses a process-wide atomic sequence.

**7.3 — Do not run the spam scorer inside a feed collector.**
OnlyFood came back empty on device. Root cause was `score()` running inside the
collector: it over-filtered hashtag- and link-heavy food posts at the ≥0.7
threshold, and an exception there could cancel the whole stream.
→ **iOS action:** OnlyFood filtering is **mute-only** in v1. If spam filtering
is added later, it goes in a `try/catch` with keep-on-error, and the threshold
is validated against real food posts first. Also audit any *existing* iOS
`SpamScorer`-inside-collector sites for the same latent cancellation bug.

**Audit (Concern 3.3):** no `SpamScorer` call exists inside a feed collector.
`FeedViewModel` / `RecipeRepository` / `HashtagFeedViewModel` / the new
`OnlyFoodFeedViewModel` never invoke it. The two existing `SpamScorer.shared.score`
sites are `NotificationsViewModel.maybeScoreReplyForSpam` and
`ThreadViewModel.maybeScoreReplyForSpam` — they run in a detached `Task` after
ingest, gated by `SafetyPreferences.spamFilterEnabled`, and cannot cancel the
subscription. Left untouched (out of scope).

**7.4 — Search relays rate-limit per connection.**
Identical filter, same connection: 99 events, then 0 events twelve seconds
later. Toggling feed modes re-queried every time, so every toggle after the
first went blank.
→ **iOS action:** OnlyFood keeps a **per-mode result cache**. Switching modes
swaps to the cached results with **no relay query**. A mode is queried once
(marked loaded on completion **regardless of event count**, so a legitimately
empty mode isn't re-throttled). Pull-to-refresh is the only re-query path.

**7.5 — Teardown CLOSE storms cause the throttling.**
Android was sending ~450 stray CLOSE frames per teardown by sweeping a fixed
subId range across all connections.
→ **iOS action:** close **only the subIds actually opened**, on the relays they
were opened on. Serialize load/toggle/pagination through one submit path that
cancels the previous job before issuing the next REQ.

**7.6 — Fork identity breaks OAuth silently (Android lesson; iOS moot).**
Google validates the *calling app* (bundle ID + signing cert) against the Cloud
project owning the client ID. The Android fork inherited Wisp's client ID, so
every sign-in failed with an unhelpful "cancelled or unavailable."
→ **iOS action:** **n/a** — Google Sign-In was removed from iOS (Concern 0.2 /
Gate 0-G struck). Keep this lesson for Android and for any future third-party
OAuth. iOS key recovery is Apple / iCloud Keychain only (see §2).

**7.7 — Optional fields in real data.**
`published_at` absent, `servings` absent, free-text prep/cook times. Live relay
coverage uneven. Real d-tags contain URL-hostile characters.
→ **iOS action:** already folded into §2. Test against **real events**, not
synthesized fixtures.

**7.8 — Same title ⇒ same d-tag ⇒ silent replace.**
→ **iOS action:** mirror the web's "make your title unique" caption. A
collision warning is a known gap, still open on Android.

**7.9 — Deletion must carry the right kind.**
A list fork/editor pushed a cover image onto the source event instead of the
republished one and silently deleted covers; a separate bug built kind-5
tombstones with the wrong `deleteKind`.
→ **iOS action:** derive `deleteKind` from `event.kind`, and include both `a`
and `k` tags on tombstones. Port `RecipeDeletion` behavior, not just its shape.

**7.10 — Sign a release build from the build system, not the IDE.**
Android's signing was Android-Studio-wizard-based, so only one machine could
produce a shippable artifact.
→ **iOS action:** wire signing + archive into `ci_scripts/` / `xcodebuild` with
credentials outside the repo, and **fail loudly** when they're absent.

**7.11 — The README lies after a fork.**
Android's README advertised removed features for weeks. This doc exists so
there's one place that doesn't.
→ **iOS action:** `AGENTS.md` gets a header pointing here as the system of
record, in Concern 0.5.

**7.12 — ObjectBox shadows `Int64(_: UInt64)` under MemberImportVisibility.**
ObjectBox declares `extension Swift.Int64: ObjectBox.UntypedIdBase {
init(_ entityId: ObjectBox.Id) }` with `Id == UInt64`. Under Swift 6
MemberImportVisibility that concrete overload beats the stdlib generic
init, so ANY file doing `Int64(someUInt64)` without `import ObjectBox`
fails to compile. Qualifying `Swift.Int64` does not help — the colliding
init is an extension ON Swift.Int64. Use `Int64(exactly:)!` to preserve
trapping without importing ObjectBox.
→ **iOS action:** never `import ObjectBox` into non-storage files to paper
over this; never substitute `truncatingIfNeeded` (wraps) or `numericCast`
(opaque). Prefer `Int64(exactly:)!`.

**7.13 — Every live-write gate holds the key until deletion is confirmed.
A hang is a leak.**
This is not a recipe-publish lesson. Any test that writes a public event
(kind 30023 recipes, kind 30001 lists, later 2.4 compose, anything else)
must keep the ephemeral key in memory until the matching delete has been
accepted and a re-query of that coordinate is gone. Passing is not
enough; cleanup is part of the gate. A hang, timeout, or runner death
**before** that confirmation is a leak — treat it as cleanup owed, not
as a failed test to retry with a fresh key.

It has now happened three times:
1. **2.3 first run** — dropped the privkey after publish. Eight real
   recipes (`iOS 2.3 Live Publish <timestamp>`, eight distinct pubkeys)
   landed on `relay.primal.net` and `nos.lol` as Recipes-tab cards
   (kind 30023, `#t zapcooking`). NIP-09 cannot remove them without that
   key. Hidden client-side by `HiddenRecipes` d-tag prefix
   `ios-2.3-live-publish-` in `RecipeRepository` (duplicated Swift /
   Kotlin / `src/lib/consts.ts`). That hide is the safety net for events
   whose keys are already gone, not a substitute for delete. Do not add
   another prefix.
2. **2.3 follow-up** — another prefix was proposed as cleanup. That is
   the anti-pattern this section exists to stop.
3. **3.1 first run** — hung ~1030s against the indexer ∪ default union
   and leaked kind-30001 Saved-list events (`d=nostrcooking-bookmarks`)
   on discarded ephemeral keys. Invisible (they are not recipes; they
   render nowhere) but the same failure: key gone, coordinate still on
   production relays. Adding a hide-list entry would not hide a
   kind-30001 and would repeat (2).

**Operational finding (3.1):** the hung indexer-union attempt never
finished; the same gate against `RelayDefaults.defaults` completed in
27.8s (primal / nos.lol / nostr.net). Live-write gates target
**defaults**, not the union. Indexers are the kind-0/3/10002 discovery
pool and do not reliably EOSE a kind-30001 REQ.

→ **iOS action:** every live-write test (any kind) holds the key until
delete is confirmed; a hang/timeout runs cleanup with that same key
instead of retrying; target `RelayDefaults.defaults`; never mint another
`HiddenRecipes` prefix. 2.4 ships this protocol too.

**7.14 — "AUTH sent" is not "AUTH accepted." Only the relay's `OK` for the
kind-22242 event id is.**
Both this fork's `GroupRelayPool` *and* the Android reference marked a
connection authenticated the moment the AUTH frame went out, and neither
parsed the relay's `["OK", <authEventId>, true/false]` verdict (khatru always
sends one). An `OK false` — clock skew, a `relay` tag not matching the
relay's `ServiceURL`, a bad key — was therefore invisible: the client
believed it was authed, replayed REQs, got `CLOSED auth-required` again, and
looped forever with an empty screen. Every "why is this AUTH relay silently
empty" debugging cycle starts here.
→ **iOS action (issue #6, `issue-6/subscribe-auth`):** `GroupRelayPool` runs
a per-connection state machine (`GroupRelayAuthState`: idle → pending(id) →
authenticated / failed(reason) / unavailable) that retains the AUTH event id
and settles **only** on the correlated `OK`. Subscriptions refused by the
relay end with one explicit terminal `GroupSubEvent` (`.authUnavailable` /
`.authFailed` / `.notMember` / `.closed`) instead of a silent empty stream,
and every replay path is bounded — nothing loops at RTT rate. Reconnect
starts the reader before any REQ and replays filters only after the machine
settles. Watch-only is classified by the relay's challenge (empty-privkey
sign failure → `.unavailable`), never pre-emptively by account type — public
data on the same relay keeps flowing. `RelayConn` (the general
`RelayPool` stack) still has the send-not-accepted weakness in bounded form —
tracked as https://github.com/zapcooking/zapcooking_ios/issues/50; do not
"fix" it as a drive-by, its blast radius includes NWC wallet subs and the DM
inbox.

---

## 8. Symbol map — Kotlin → Swift

Port targets, roughly in build order. LOC is the Kotlin source size, as a
rough effort signal only.

| Kotlin (Android) | LOC | Swift target | Phase |
|---|---|---|---|
| `nostr/Nip98.kt` + `Nip98HeaderCache.kt` | 245 | `Nip98.swift` | 0.6 |
| `api/ZapCookingApi.kt` | 983 | `ZapCookingApi.swift` | 0.7 |
| `nostr/RecipeParser.kt` | 419 | `RecipeParser.swift` | 1.1 |
| `repo/RecipeRepository.kt` | 1174 | `RecipeRepository.swift` | 1.2 |
| `ui/screen/RecipeDetailScreen.kt` + `ui/component/RecipeBody.kt` | 590 | `RecipeDetailView.swift` (branch `ArticleView`) | 1.3 |
| `viewmodel/RecipeDetailViewModel.kt` | 182 | `RecipeDetailViewModel.swift` | 1.3 |
| `nostr/IngredientScaler.kt` | 188 | `IngredientScaler.swift` | 1.4 |
| `ui/screen/RecipeFeedScreen.kt` + `RecipeCard.kt` | 1243 | `RecipeFeedView.swift`, `RecipeCardView.swift` | 1.5 |
| `viewmodel/RecipeFeedViewModel.kt` | 158 | `RecipeFeedViewModel.swift` | 1.5 |
| `ui/screen/RecipeTagFeedScreen.kt` + `nostr/RecipeTagCatalog.kt` | 280 | `RecipeTagFeedView.swift` | 1.7 |
| `viewmodel/CookingTimerViewModel.kt` + `FloatingTimerBar.kt` + `TimerCompletionOverlay.kt` + `CookingUtilitiesSheet.kt` (timer tab) | 476+ | `CookingTimerStore.swift`, `FloatingTimerBar.swift`, `TimerCompletionOverlay.swift`, `CookingUtilitiesSheet.swift` | **1.8a Gadgets timers** — global sheet (drawer Gadgets), **not cook mode**. Android cook mode is unwired (`onStartCooking = null`). Converter tab is a follow-up. |
| — (Android stub only: `onStartCooking = null`) | — | `CookModeView` + `CookModeViewModel` + `CookWakeLock` (1.8b) | **1.8b cook-mode pager — iOS-original**, not a port. Collapsible ingredients panel. After 1.8a. |
| `nostr/RecipeSerializer.kt` | 169 | `RecipeSerializer.swift` | 2.1 |
| `nostr/RecipeFormat.kt` + `RecipeFormats.kt` + `Nip23RecipeFormat.kt` + `Nip333RecipeFormat.kt` | 374 | `RecipeFormat.swift` … | 2.2 |
| `repo/RecipePublisher.kt` | 390 | `RecipePublisher.swift` | 2.3 |
| `ui/screen/RecipeComposeScreen.kt` + `viewmodel/RecipeComposeViewModel.kt` | 996 | `RecipeComposeView.swift` + VM | 2.4 |
| `ui/screen/SousChefScreen.kt` + `viewmodel/SousChefViewModel.kt` + `souschef/*` | 1172 | `SousChefView.swift` + `SousChefViewModel.swift` (incl. `SousChefGate` = Android `SousChefPublishConfirm`+`SousChefDetect`) + `SousChefImportService.swift` (DTOs live here, not in `ZapCookingApi.swift`) — **URL mode only**; image/text + upsell banner arrive with P2 | 2.5 |
| `repo/RecipeBookmarkRepository.kt` | 985 | `RecipeBookmarkRepository.swift` | 3.1 |
| `ui/component/RecipeListChooserSheet.kt` | 190 | `wisp/RecipeListChooserSheet.swift` | **3.1b** |
| `ui/component/ActionBar.kt` recipe bookmark | — | `BookmarkActionTarget` + `RecipeBookmarkButton` + `ArticleActionBar` recipe branch | **3.1b** |
| `nostr/FoodHashtags.kt` + `FoodTopics.kt` + `repo/OnlyFoodFilter.kt` | 277 | `FoodHashtags.swift` … | 3.3 |
| `viewmodel/OnlyFoodFeedViewModel.kt` + `ui/screen/OnlyFoodFeedScreen.kt` | 1136 | `OnlyFoodFeedViewModel.swift` + View | 3.3 |
| `relay/AuthedRelayReader.kt` + `RelayPool.kt` `authCompleted`/`authenticatedRelays` | 155+ | `GroupRelayPool` NIP-42 state machine: `GroupRelayAuthState` + `GroupSubEvent` terminals (`GroupRelayPool.swift`) — improves on the reference: settles on the AUTH `OK`, not on send (§7.14) | issue #6 |
| `nostr/NourishParser.kt` + `repo/NourishRepository.kt` | 639 | `wisp/NourishParser.swift`, `wisp/NourishRepository.swift`, `wisp/NourishDiscovery.swift` | **3.5 read** (compute deferred) |
| `ui/component/NourishCard.kt` + `NourishSectionPanels.kt` | 442 | `wisp/NourishCard.swift` | **3.5** (card only; compute panels deferred) |
| `ui/screen/NourishExploreScreen.kt` + `viewmodel/NourishExploreViewModel.kt` | — | `wisp/NourishExploreView.swift` + VM | **3.5** (moved up from item 15) |
| `nostr/Nip56.kt` + `ui/screen/ReportsScreen.kt` | 398 | `Nip56.swift` + `ReportSender` + `ReportedContent` + `ReportSheet` (reporter path; admin inbox not ported) | 4.1 |
| `ui/screen/CheffyScreen.kt` + `viewmodel/CheffyViewModel.kt` + `cheffy/Cheffy.kt` + `CheffyIcon.kt` | 804 | `CheffyView.swift` … | 5 |
| `mealplan/*` + `repo/GroceryRepository.kt` + `PlannerRepository.kt` + `nostr/GroceryEvents.kt` | 1550 | grocery + planner | 5 |
| `nostr/Nip22.kt` | 169 | `Nip22.swift` | 5 |
| `util/RecipeTrend.kt` + `repo/RecipeTrendCache.kt` + `RecipeTrendPill.kt` | 460 | trend pill | 5 |

**Explicitly NOT ported:** `nostr/SignerIntentBridge.kt`,
`RemoteSigner` (NIP-55/Amber is Android-only), the `zapstore`/`play` flavor
machinery, `repo/NofferClient.kt` + CLINK (P3), and
`requestCreditInvoice`/`checkCreditStatus` (§4.3 — must not ship on iOS).

---

## 9. Open questions Seth owns

1. **Gate 0-A** — **answered: `cooking.zap.app` / `Z26TJQZZWC`** (see §5 Gate 0).
2. **Gate 0-B** — **answered / moot** — no live Capacitor listing; reuse orphaned ASC draft.
3. **Gate 0-C** — **answered: iOS 18.0** (see §5 Gate 0 table).
4. **Gate 0-D** — read-only accounts on iOS: supported or not?
5. **Gate 0-E** — tab architecture (proposal in §5)
6. **Gate 0-F** — zaps on posts: ship, or profile-only from day one?
   ⚠️ §4.2 already carries a written ruling (compile-time
   `FeatureFlags.zapsOnPosts` kill switch, budget one rejection round). Confirm
   §4.2 is a ruling and this closes; say it was a proposal and it stays open.
6a. **Gate 0-H** — **CLOSED Aug 9: "DMs should be open to any relay."** We stop
   publishing a kind-10050 on a member's behalf; there is no default DM relay.
   Build is **Concern 0.8** (three deletions + two fallbacks + one UI guard +
   one string — not a pure deletion; private zaps and private reactions ride
   the same list, and the "Broadcast DM Relays" button becomes a fourth publish
   path the moment the seed is gone).
7. ~~**Creator starter pack** — the curated food-creator list is still owed on
   *both* platforms~~ **Resolved (C-J):** there is no list to write. Both
   platforms read the curator account's kind-3 follow list live
   (`319ad3e7…`). Keeping the pack current means following food creators
   from that account — ops, not a release asset.
8. **Privacy policy correction** — the two false retention claims block the
   App Privacy label (§4.4). Web-repo work that gates iOS submission.
9. **Timeline** — is there a target submission date, and does it sit before or
   after the Android mid-August Play push?
10. **Restore `relay.damus.io` to the default sets?** Concern 0.2 removed it
   from 35 files on a shutdown claim the 2026-09-07 probe disproved (§2
   Relays note). The removal narrowed `fallbacks`, `onboarding`, and the
   discovery pool for no reason, and Android (#205/#206) did the same. Not
   part of Concern 1; recorded here, not acted on. If restored, restore on
   both platforms in the same week so the role sets stay in lockstep.


## App Review notes — Guideline 1.2 (UGC): group rooms

Apple cited the 1.5 review under Guideline 1.2 and named five required
precautions, including a mechanism to flag content and a mechanism to block
abusive users. iOS has had Report and Block on posts, recipes and profiles
since Concern 4.1; issue #135 adds them to NIP-29 group rooms (per-message
Report and Block in the bubble's long-press menu, Block and, for admins,
Remove & ban in Room info). A reviewer cannot see what the relay can do, so
the operator path has to be stated. Paste the following into the App Store
Connect review notes for the next submission:

> **Group chat moderation.** Chat rooms are hosted on a relay we operate
> (pantry.zap.cooking). Every message can be reported from its long-press
> menu; a report is a signed, public NIP-56 event addressed to the room's
> admins and to Zap Cooking's moderation accounts, and the reported message
> is hidden for the reporter immediately. Any member can block another
> member (long-press a message, or Room info → member menu); blocking hides
> that person's messages and posts everywhere in the app and is synced
> across the user's devices. Room admins can remove and ban a member from
> the room (Room info → member menu → Remove & ban), which the relay
> enforces: a banned member cannot rejoin, even with an invite. Relay
> operators can additionally delete individual messages server-side.
> Reports reach support@zap.cooking and are reviewed and acted on within
> 24 hours. The app's Terms (accepted at sign-up) prohibit objectionable
> content and abusive behaviour.

Keep this paragraph true: the 24-hour commitment and the support address
are the parts a reviewer will test.
