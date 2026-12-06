# Gate 278: a Recipes tab on every profile

Branch `concern/profile-recipes-tab`, cut from main at d07f593 (after #276).
**Code frozen at 36323fe.** This file is the only commit after it, and it is
the HEAD commit. A review fix breaks the freeze: push a fresh gate file last.

Changes: `RecipeRepository.swift` (per-pubkey `RecipeAuthorSession`, weakly
held), `ProfileTabs.swift` (`ProfileTab.recipes`, `RecipesTabView`),
`ProfileView.swift`, `ProfileViewModel.swift`,
`wisp/ProfileRecipesHarness.swift` (new, DEBUG), `wisp/wispApp.swift` (the
harness launch argument, DEBUG), `wispTests/ProfileRecipesSessionTests.swift`,
`wispUITests/ProfileRecipesScreenshotsUITests.swift`, eight screenshots.
The four root files already existed; all new Swift files are under
synchronized folders. No My Kitchen file is edited. No composer or
published-text field is touched.
**pbxproj:** `git diff origin/main...HEAD -- wisp.xcodeproj` is empty.
xcodebuild re-sorted `project.pbxproj` in the working tree during builds; that
was restored each time and is not committed.

## Toolchain and destination
Mac Studio, Xcode 27.2 (27B52),
`platform=iOS Simulator,id=90B23E20-BA47-4AD0-98EF-175513626A4B`
(iPhone 18 Pro, iOS 27.2), pre-booted with `ci_scripts/preboot-sim.sh`.
Same commands as `gates/237-schedule-api-client.md`.

## Results

| | passed | failed | skipped | total |
|---|---|---|---|---|
| #276's branch, 2766b1c (main's tree at d07f593) | 2279 | 7 | 24 | 2310 |
| Branch, 36323fe | 2299 | 7 | 24 | 2330 |
| Difference | +20 | 0 | 0 | +20 |

The +20 is `ProfileRecipesSessionTests`. The first row is #276's gate run;
main at d07f593 is that tree plus its gate file and was not run again.

**The seven failures are this machine's baseline and nothing else:**

- the known set: #4 `FeedRenderableTests/mentionTaggedNoteFollowsReplyGate`,
  #117 and #134 in `ColorHierarchyTests`;
- `BlockInstantHideTests/thread_swapsBlockedRepliesForThePlaceholder` (#238,
  #264);
- `SafetyTests/notificationDropsReplyInBlockedSubThread`,
  `SafetyTests/notificationIngestZapJudgedByResolvedActor`,
  `SafetyTests/purgeNonWotQualifiedScrubsInMemoryItems` (#57).

Four of those are outside `KNOWN_FAILURES`, so `gate.sh --parse` prints FAIL
for main and for this branch alike.

| gate | result |
|---|---|
| Build | TEST BUILD SUCCEEDED |
| Warnings | none new in a touched file (incremental log). The four in `ProfileViewModel.swift` (138, 438, 506, 655) are main's 133, 433, 501, 650 moved down five lines. Not compared against a cold build of main |
| Full serial `wispTests` | 2299 / 7 / 24 / 2330 |
| `ProfileRecipesSessionTests` | 20 of 20 pass |
| `RecipeAuthoredFeedTests`, `RecipeRepositoryTests` | pass unchanged |
| UI | `ProfileRecipesScreenshotsUITests` 4 of 4 on iPhone 17e (iOS 27.2) and 4 of 4 on iPhone 18 Pro Max (iOS 27.2) |
| pbxproj | no diff |

The UI suite was the only `wispUITests` suite run.

## Navigation check

Five stacks host `ProfileView` in `MainView` (feed, recipes, kitchen, search,
notifications); each applies `.recipeNavigation`, so a card opens the reader.
This was read from the code, not tapped through in the real app: the UI test
runs the harness stack, whose destination is a label naming the pushed route.

The sixth host, the Social Graph sheet, cannot open a recipe card, by ruling
for this PR. On the simulator its View Profile button did not push a profile
at all (real `SocialGraphView` in a throwaway harness, not committed). Both
are issue #277.

## Session lifetime

Released, not capped. `ProfileViewModel.recipeSession` is the only strong
reference; `RecipeRepository` holds sessions weakly and the fetch task
re-acquires the session after each suspension. Covered by
`session_isReleasedWhenItsScreenLetsGo` at the repository level. That a
popped `ProfileView` actually frees its view model was not measured.

## Screenshots
`docs/screenshots/profile/`, real `ProfileView` in
`-ProfileRecipesHarness <scenario>` (DEBUG), each on `-iphone-17e` and
`-iphone-18-pro-max`:

- `profile-recipes-own-*.png`, `profile-recipes-other-*.png`
- `profile-recipes-own-empty-*.png`, `profile-recipes-other-empty-*.png`

The harness is not offline: `ProfileView` and the session query relays for
made-up pubkeys and get nothing. Posters are flat colours.

## Left for the device pass
- A real author's recipes on a real profile, and the reader opening from a card.
- Viewing another profile's Recipes tab, then My Kitchen › Published.
- The eleven-tab bar by hand: scrolling it and the trailing fade.
