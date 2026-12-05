# Gate 268: engagement on anything of mine notifies, not only on recent notes (notification ownership B of E)

Branch `fix/notification-ownership`, cut from main at 00f037c (after #261 and
#267).
**Code frozen at 11435e4.** This file is the only commit after it, and it is
the HEAD commit. A review fix breaks the freeze: push a fresh gate file last.

Changes: `NotificationRepository.swift`, `NotificationsViewModel.swift`,
`NotificationItem.swift` (one field), `EventStore.swift` (one new query),
new `wisp/NotificationOwnership.swift`, new
`wisp/NotificationTargetResolver.swift`,
`wispTests/NotificationOwnershipTests.swift`. No view file is touched, so no
screenshots. No composer or published-text field is touched.

**pbxproj:** `git diff origin/main...HEAD -- wisp.xcodeproj` is empty. Both
new files are under `wisp/` and register themselves.
The working tree on the gate machine did carry an uncommitted
`project.pbxproj` change during the run: Xcode, open on the project, had moved
the eight Nip71 / VideoCache / VideoRoute / VideoCardView lines that #256 added
into sorted position. Same lines, new order, nothing added or removed. It is
not from this branch and is not committed.

## Toolchain and destination
Mac Studio, Xcode 27.2 (27B52),
`platform=iOS Simulator,id=90B23E20-BA47-4AD0-98EF-175513626A4B`
(iPhone 18 Pro, iOS 27.2), pre-booted with `ci_scripts/preboot-sim.sh`.
Same commands as `gates/237-schedule-api-client.md`.

## Results

| | passed | failed | skipped | total |
|---|---|---|---|---|
| Branch, 11435e4 | 2248 | 8 | 24 | 2280 |

Main at 00f037c was not run on its own. The comparison is the failure set,
which is this machine's baseline of eight and nothing else:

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
| Build | TEST BUILD SUCCEEDED; no warning in a new file or on a changed line. `EventStore.swift` keeps its existing warnings (lines 29, 56, 517, 623 on this branch; the added query is lines 406 to 431) |
| `NotificationOwnershipTests` | 37 of 37 pass (11 from #267, 26 new) |
| pbxproj | no diff on the branch |

## Before the fix

The Step 1 tests restored here were run on main at f7aa6e2 before any fix and
failed there: `reaction_onMyRecipeCoordinate_notifies`,
`repost_ofMyRecipeCoordinate_notifies`,
`zap_onMyRecipeCoordinate_withAnUnknownEventId_notifies`,
`zap_carryingOnlyMyCoordinate_notifies`,
`reaction_onAPostOfThisKindIJustPublished_notifies` (six kinds), and the
poll-vote reload (then asserted through `loadNotifications`; it now asserts
the new `loadPollVotes`). Their guards passed there and pass here.

The other new tests call code this branch adds (`mergeSelfEventIds`,
`NotificationTargetResolver`, `recentSelfEventIds`, the coordinate and author
slot rules), so they cannot be compiled against main.
