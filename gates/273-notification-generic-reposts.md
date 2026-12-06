# Gate 273: a kind-16 generic repost of mine gets a notification row (notification ownership E of E)

Branch `fix/notification-generic-reposts`, cut from main at 17409f6 (after #270).
**Code frozen at e4e44dc.** Only this file changes after it (two commits: the file, then a correction
to its last paragraph), and it is the HEAD commit. A review fix breaks the freeze: push a fresh gate file last.

Changes: `wisp/NotificationOwnership.swift` (`repostKinds`, `pTaggedKinds`),
`NotificationRepository.swift` (`ingest` dispatch, `engagementTargetId`),
`NotificationsViewModel.swift` (the `#p` subscription and backfill filters
read `pTaggedKinds`), `EventStore.swift` (`persistedKinds`,
`loadNotifications`), `wispTests/NotificationOwnershipTests.swift`.
No view, composer or published-text field is touched, so there are no
screenshots: a kind-16 repost draws the row a kind-6 repost already draws.
**pbxproj:** `git diff origin/main...HEAD -- wisp.xcodeproj` is empty.

## Toolchain and destination
Mac Studio, Xcode 27.2 (27B52),
`platform=iOS Simulator,id=90B23E20-BA47-4AD0-98EF-175513626A4B`
(iPhone 18 Pro, iOS 27.2), pre-booted with `ci_scripts/preboot-sim.sh`.
Same commands as `gates/237-schedule-api-client.md`.

## Results

| | passed | failed | skipped | total |
|---|---|---|---|---|
| #270's branch, 6ff140d (main's tree at 17409f6) | 2264 | 8 | 24 | 2296 |
| Branch, e4e44dc | 2271 | 8 | 24 | 2303 |
| Difference | +7 | 0 | 0 | +7 |

The +7 is the new kind-16 tests. The first row is #270's gate run; main at
17409f6 is that tree plus its gate file and was not run again.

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
| Build | TEST BUILD SUCCEEDED |
| Warnings in touched files | none new. `EventStore.swift` keeps its six from main, moved down by the two comment lines added above them (31, 58 ×2, 519, 625) |
| `NotificationOwnershipTests` | 52 of 52 pass (45 from #267 to #270, 7 new) |
| pbxproj | no diff |

The warning row was read from an incremental build log, which lists every
file this branch recompiled, the five touched files among them. It is not a
cold-build count of the whole project.

## Before the fix

`genericRepost_ofMyEvent_notifies` was run on main at f7aa6e2 in Step 1 and
failed there: `ingest` has no case for kind 16 and returned false. The seven
tests here were not run against main's tree again. Five cannot pass without
the fix by construction: four assert a row from a kind 16 (by id, by
coordinate, with and without an id, and through the resolver), `pTaggedKinds`
does not exist on main, and kind 16 is outside main's `persistedKinds`. Two
are guards that pass on main for the wrong reason, because nothing of kind 16
notifies there.
