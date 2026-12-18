# GATE — concern/ai-consent (PR #285: ask before Cook+ AI features send anything to OpenAI, Guideline 5.1.2(i))

Branch cut from origin/main at 794400f (2.14 + #284). One code commit:
- **47cd811**: `AiConsent` / `AiConsentStore` / `AiConsentView`, the consent
  hold in Cheffy, Note Review and AI alt text, the Privacy card on
  Settings → Account, and `AiConsentTests`.

**Code frozen at 47cd811.** This file is the only commit after it and is the
HEAD commit. A review fix breaks the freeze, so push a fresh gate file last.

Ships as **2.14 build 3**. After merge: `CURRENT_PROJECT_VERSION` 2 → 3 at
all 8 sites with sed (`MARKETING_VERSION` stays 2.14); that bump is the only
pbxproj diff.

## Gate 1: no AI request without consent
Every path to an AI endpoint now passes the consent check:
- **Cheffy** (`/api/zappy`): `CheffyService().send` is reached only through
  `CheffyViewModel.dispatch`, called only from `send` and `retry`. Both
  check `consent.isGranted` first and otherwise hold the turn in
  `consentRequest` (the sheet). `allowConsent` grants, then replays the held
  turn through the same `send` / `retry`.
- **Note Review** (`/api/zappy/note-review`): `draftRequest` is called only
  from `run`, reached only from `runWithConsent` (stored consent, or a key
  that can't sign, which errors before any request), `applyPreflight(.send)`
  and `allowConsent`. `choose` and `regenerate` go through `runWithConsent`.
- **AI alt text** (`/api/zappy/ask-photo`): `AltTextGenerator.generate` is
  called only from the editor's `generateWithAI`, inside the `generate`
  closure of `generateWithConsent`, which runs it only on `.send`.
- **Sous Chef** (`/api/extract-recipe/public`): out of scope by ruling
  (anonymous request, public URL, no public key).

## Gate 2: a non-member never sees the prompt
- **Cheffy:** a verified non-member is `gate == .notMember` (no composer),
  and `send` returns before the consent check.
- **Note Review / alt text (option a):** before consent, the NIP-98 owner
  check (`/api/membership/check-status`, no AI) runs. `owner ∧ ¬isActive`
  → the existing members-only message, nothing sent, no prompt.
- Residual: a non-member whose owner check *fails* (network) sees the
  prompt, because the request might reach OpenAI. The server then 403s
  before OpenAI. Approved trade-off: a non-member holding web-bought Note
  Review credits can no longer spend them on iOS.

## Gate 3: storage and withdrawal
- `ai_consent_version_<pubkey>` in UserDefaults; granted iff stored ≥
  `AiConsent.currentVersion` (1). Per account.
- Ends in `_<pubkey>`, so `AccountDeletion.sweepDefaults` removes it
  (tested); `DeleteAccountView` untouched.
- Settings → Account → **Privacy** card: shown on the US storefront or when
  consent is stored. Withdraw removes the key; the next AI request asks.

## Gate 4: full serial suite
Studio, Xcode 27.2, iPhone 18 Pro (iOS 27.2) `90B23E20-…`, preboot,
`-parallel-testing-enabled NO -collect-test-diagnostics never
-only-testing:wispTests`, at 47cd811:

**2339 passed / 7 failed / 24 skipped / 2370 total.** `gate.sh --parse`:
PASS, failure set is exactly the known seven:
`FeedRenderableTests/mentionTaggedNoteFollowsReplyGate` (#4), the two
`ColorHierarchyTests` contrast-floor tests (#117 / #134),
`BlockInstantHideTests/thread_swapsBlockedRepliesForThePlaceholder` (#238)
and the `SafetyTests` trio (#57). 2.14 build 2 ran 2320 passed; the +19 are
the 19 `AiConsentTests`, all passing.

## Gate 5: warnings in touched files
One warning in a touched file: `AltTextViews.swift:385`
(`service: AltTextService = AltTextService()`), pre-existing on main as
line 323, moved by the additions above it. None in `AiConsent.swift`,
`AiConsentView.swift`, `AccountSettingsView.swift`, `CheffyView.swift`,
`CheffyViewModel.swift`, `NoteReviewSheet.swift`,
`NoteReviewViewModel.swift` or the tests.

## Gate 6: no pbxproj diff
`git diff origin/main...HEAD -- wisp.xcodeproj/project.pbxproj` is empty.
New files are under `wisp/` and `wispTests/` (synchronized groups).

## Gap: screenshots
No simulator screenshots in this PR: the consent step needs a signed-in
account on the US storefront, and there's no DEBUG harness for these
screens yet. The hand pass below covers the visuals.

## Hand pass (Seth, device, US storefront)
1. Member account, no consent: open Cheffy, type, Send → "Cheffy uses AI"
   sheet; text stays in the composer.
2. **Not now** → nothing in the thread, nothing sent; Send again → sheet again.
3. **Allow** → the message sends and the composer clears.
4. Second Send → no sheet.
5. Settings → Account → Privacy shows "Allowed"; **Withdraw** → "Not
   allowed"; next Cheffy Send → sheet again.
6. Note Review and "Generate with AI" (alt text), member, after
   withdrawing: consent step inside the sheet; Not now → back where you
   were; Allow → draft / description arrives.
7. Non-member account: Note Review and Generate with AI → members-only
   message, no consent step; Cheffy → gate screen, no sheet.
8. Privacy Policy link opens zap.cooking/privacy in Safari.
