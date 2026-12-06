# Gate 275: a notification row on my recipe opens the current version from its coordinate

Branch `fix/notification-row-target`, cut from main at 94afdd2 (after #273).
**Code frozen at a2c5c07.** This file is the only commit after it, and it is
the HEAD commit. A review fix breaks the freeze: push a fresh gate file last.

Changes: `wisp/NotificationRowTarget.swift` (new, pure),
`wisp/NotificationRowView.swift` (the card under a reaction / repost / zap
row), `wisp/NotificationRowTargetHarness.swift` (new, DEBUG),
`wisp/wispApp.swift` (the harness launch argument, DEBUG),
`wispTests/NotificationRowTargetTests.swift`,
`wispUITests/NotificationRowTargetScreenshotsUITests.swift`, seven
screenshots. All new Swift files are under synchronized folders.
No composer or published-text field is touched.
**pbxproj:** `git diff origin/main...HEAD -- wisp.xcodeproj` is empty.

## Toolchain and destination
Mac Studio, Xcode 27.2 (27B52),
`platform=iOS Simulator,id=90B23E20-BA47-4AD0-98EF-175513626A4B`
(iPhone 18 Pro, iOS 27.2), pre-booted with `ci_scripts/preboot-sim.sh`.
Same commands as `gates/237-schedule-api-client.md`.

## Results

| | passed | failed | skipped | total |
|---|---|---|---|---|
| #273's branch, e4e44dc (main's tree at 94afdd2) | 2271 | 8 | 24 | 2303 |
| Branch, a2c5c07 | 2278 | 8 | 24 | 2310 |
| Difference | +7 | 0 | 0 | +7 |

The +7 is `NotificationRowTargetTests`. The first row is #273's gate run;
main at 94afdd2 is that tree plus its gate files and was not run again.

**The eight failures are this machine's baseline and nothing else:**

- the known set: #4 `FeedRenderableTests/mentionTaggedNoteFollowsReplyGate`,
  #117 and #134 in `ColorHierarchyTests`;
- `BlockInstantHideTests/thread_swapsBlockedRepliesForThePlaceholder` (#238,
  #264);
- `SafetyTests/notificationDropsReplyInBlockedSubThread`,
  `SafetyTests/notificationIngestZapJudgedByResolvedActor`,
  `SafetyTests/purgeNonWotQualifiedScrubsInMemoryItems` (#57);
- `BreezConfigTests/sdkVersionMatchesResolvedPackage` (#263).

Five of those are outside `KNOWN_FAILURES`, so `gate.sh --parse` prints FAIL
for main and for this branch alike.

| gate | result |
|---|---|
| Build | TEST BUILD SUCCEEDED; no warning in a touched file (incremental log) |
| `NotificationRowTargetTests` | 7 of 7 pass |
| UI | `NotificationRowTargetScreenshotsUITests` 3 of 3, `NotificationRowScreenshotsUITests` 2 of 2, on `shots-iphone-18pro` |
| pbxproj | no diff |

## Before the fix

The harness and a screenshot-only UI test were run against main's
`NotificationRowView` first (same branch, before the view was edited):

- coordinate only: nothing under the row (`row-target-coordinate-only-before.png`);
- coordinate beside an id that is someone else's note: that note is shown
  (`row-target-coordinate-with-foreign-id-before.png`);
- my recipe by id only: the recipe card, and a tap pushed `RecipeRoute`.
  This case already worked and is not changed.

The asserting UI tests were not run against the old view. The first two
would fail there by what the before shots show: no recipe card to find.

## Screenshots
`docs/screenshots/notifications/`, real `NotificationRowView` in
`-NotificationRowTargetHarness <scenario>` (DEBUG):

- `row-target-coordinate-only-before.png` / `-after.png`
- `row-target-coordinate-with-foreign-id-before.png` / `-after.png`
- `row-target-coordinate-only-opened.png`: after the tap
- `row-target-recipe-by-id.png`, `row-target-recipe-by-id-opened.png`:
  the id-only check, same before and after this branch

The "opened" screens are a label naming the pushed route, as in
`-RecipeGridHarness`, not the real reader. The harness proves which route
the row pushes; it does not run `MainView`'s destinations.

`merged-zaps-pill-horizontal.png` and `profile-zap-row.png` were not re-shot.
Their rows are collapsed, and their tests passed unchanged.
