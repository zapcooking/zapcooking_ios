# Gate 269: notification relays are picked in a fixed order, read relays first (notification ownership C of E)

Branch `fix/notification-relay-selection`, cut from main at 2ad1e18 (after
#268).
**Code frozen at 6237a50.** This file is the only commit after it, and it is
the HEAD commit. A review fix breaks the freeze: push a fresh gate file last.

Changes: `NotificationsViewModel.swift` (the two `notifRelays` sites), new
`wisp/NotificationRelaySelection.swift`, new
`wispTests/NotificationRelaySelectionTests.swift`, one paragraph in
`ZAPCOOKING_IOS_BUILD.md`. No screen changes, so no screenshots. No composer
or published-text field is touched.

**pbxproj:** `git diff origin/main...HEAD -- wisp.xcodeproj` is empty. The
new file is under `wisp/` and registers itself. The working-tree re-sort that
Xcode makes while it is open on the project (the eight lines #256 added) was
discarded before the branch was cut and came back during the run. It is not
from this branch and is not committed.

## Toolchain and destination
Mac Studio, Xcode 27.2 (27B52),
`platform=iOS Simulator,id=90B23E20-BA47-4AD0-98EF-175513626A4B`
(iPhone 18 Pro, iOS 27.2), pre-booted with `ci_scripts/preboot-sim.sh`.
Same commands as `gates/237-schedule-api-client.md`.

## Results

| | passed | failed | skipped | total |
|---|---|---|---|---|
| #268's branch, 11435e4 (main's tree at 2ad1e18) | 2248 | 8 | 24 | 2280 |
| Branch, 6237a50 | 2256 | 8 | 24 | 2288 |
| Difference | +8 | 0 | 0 | +8 |

The +8 is the new suite. The first row is #268's gate run; main at 2ad1e18 is
that tree plus its gate file, and was not run again.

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
| `NotificationRelaySelectionTests` against the old pick | 2 pass, 6 fail |
| `NotificationRelaySelectionTests` on the branch | 8 of 8 pass |
| pbxproj | no diff on the branch |

## Tests first

The tests were written and run before the fix, against the old expression
moved unchanged into `selectNotifRelays` (a `Set` of all three lists,
`prefix(cap)`, `sorted()`). Six failed, including
`readRelays_areNeverDroppedWhileAScoredOrFallbackRelayIsKept` and
`result_isIdenticalAcrossRepeatedCalls`. The two that passed were `capIsTen`
and `duplicates_areKeptOnce_atTheirFirstPlace`, whose four expected relays
happen to be in alphabetical order.

One limit of that red run: inside a single process a `Set` with the same
contents iterates the same way each time, so the 200 repeated calls agreed
with each other even on the old code. `result_isIdenticalAcrossRepeatedCalls`
failed there on its last assertion, which pins the one answer the ordering
rule allows. That is what makes the result the same in the next process too.
