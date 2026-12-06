# Gate 270: a zap to my profile gets a notification row (notification ownership D of E)

Branch `fix/notification-profile-zaps`, cut from main at d5e084c (after #269).
**Code frozen at 6ff140d.** This file is the only commit after it, and it is
the HEAD commit. A review fix breaks the freeze: push a fresh gate file last.

Changes: `NotificationRepository.swift` (`classifyZap`, new
`classifyProfileZap`), `NotificationItem.swift` (one field),
`NotificationIcon.swift` (`actionText(for:)`), `wisp/NotificationRowView.swift`
(one line, the verb), `NotificationsViewModel.swift` (the zap fold key),
`wisp/NotificationRowHarness.swift` (DEBUG, a second row),
`wispTests/NotificationOwnershipTests.swift`,
`wispUITests/NotificationRowScreenshotsUITests.swift`, two screenshots.
No composer or published-text field is touched.
**pbxproj:** `git diff origin/main...HEAD -- wisp.xcodeproj` is empty, and the
working tree was clean for this run.

## Toolchain and destination
Mac Studio, Xcode 27.2 (27B52),
`platform=iOS Simulator,id=90B23E20-BA47-4AD0-98EF-175513626A4B`
(iPhone 18 Pro, iOS 27.2), pre-booted with `ci_scripts/preboot-sim.sh`.
Same commands as `gates/237-schedule-api-client.md`.

## Results

| | passed | failed | skipped | total |
|---|---|---|---|---|
| #269's branch, 6237a50 (main's tree at d5e084c) | 2256 | 8 | 24 | 2288 |
| Branch, 6ff140d | 2264 | 8 | 24 | 2296 |
| Difference | +8 | 0 | 0 | +8 |

The +8 is the new profile-zap tests. The first row is #269's gate run; main
at d5e084c is that tree plus its gate file and was not run again.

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
| Build | TEST BUILD SUCCEEDED; no warning in a touched file |
| `NotificationOwnershipTests` | 45 of 45 pass (37 from #267 and #268, 8 new) |
| UI screenshots | `NotificationRowScreenshotsUITests` 2 of 2 pass |
| pbxproj | no diff |

## Before the fix

`profileZap_notifies` was run on main at f7aa6e2 in Step 1 and failed there:
`ingest` returned false for a receipt with no `e` tag. The eight tests here
were not run against main's tree again. Five of them assert a profile-zap row
and cannot pass without `classifyProfileZap`; the other three are guards.

## Screenshots
`docs/screenshots/notifications/`, from the real `NotificationRowView` in
`-NotificationRowHarness` (DEBUG), on the `shots-iphone-18pro` simulator:

- `profile-zap-row.png`: new. The second row: "Amelia zapped your profile",
  2.1k under the bolt.
- `merged-zaps-pill-horizontal.png`: re-shot, because the harness screen now
  has the second row under it. The first row is unchanged.

In both, the actor names are dark on the dark background. That is how the
harness already rendered before this branch (the committed
`merged-zaps-pill-horizontal.png` from #230 shows the same), so it is the
harness, not this change. It was not investigated here.
