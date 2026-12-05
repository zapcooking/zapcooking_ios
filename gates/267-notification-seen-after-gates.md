# Gate 267: a notification event is marked seen only after it classifies and passes every gate (notification ownership A of E)

Branch `fix/notification-seen-after-gates`, cut from main at f7aa6e2.
**Code frozen at 0de2871.** This file is the only commit after it, and it is
the HEAD commit. A review fix breaks the freeze: push a fresh gate file last.

Changes: `NotificationRepository.swift` (`ingest` only), new
`wispTests/NotificationOwnershipTests.swift`. No screen changes, so no
screenshots. No composer or published-text field is touched.
**pbxproj:** `git diff origin/main...HEAD -- wisp.xcodeproj` is empty.

## Toolchain and destination
Mac Studio, Xcode 27.2 (27B52),
`platform=iOS Simulator,id=90B23E20-BA47-4AD0-98EF-175513626A4B`
(iPhone 18 Pro, iOS 27.2), pre-booted with `ci_scripts/preboot-sim.sh`.
Same commands as `gates/237-schedule-api-client.md`.

## Results

| | passed | failed | skipped | total |
|---|---|---|---|---|
| Baseline, main f7aa6e2 | 2187 | 8 | 24 | 2219 |
| Branch, 0de2871 | 2198 | 8 | 24 | 2230 |
| Difference | +11 | 0 | 0 | +11 |

The +11 is the new suite.

**The eight failures are the same on both.** This machine's baseline for
main at f7aa6e2:

- the known set: #4 `FeedRenderableTests/mentionTaggedNoteFollowsReplyGate`,
  #117 and #134 in `ColorHierarchyTests`;
- `BlockInstantHideTests/thread_swapsBlockedRepliesForThePlaceholder` (#238;
  missing from `KNOWN_FAILURES`, #264);
- `SafetyTests/notificationDropsReplyInBlockedSubThread`,
  `SafetyTests/notificationIngestZapJudgedByResolvedActor`,
  `SafetyTests/purgeNonWotQualifiedScrubsInMemoryItems` (#57);
- `BreezConfigTests/sdkVersionMatchesResolvedPackage` (#263).

Five of those are outside `KNOWN_FAILURES`, so `gate.sh --parse` prints FAIL
for main and for this branch alike.

| gate | result |
|---|---|
| Build | TEST BUILD SUCCEEDED; no warning in either touched file |
| `NotificationOwnershipTests` before the fix | 6 pass (the guards), 5 fail (the finding) |
| `NotificationOwnershipTests` after the fix | 11 of 11 pass |
| pbxproj | no diff |

## The three SafetyTests cases (#57)

The suite repeats their assertions on a private `NotificationRepository()`
(the `guard_…` tests). Those pass on main and on this branch, so the behaviour
the three cases describe is intact on both.

Why the originals fail here was measured with a throwaway test (not
committed) that binds `NotificationRepository.shared`, sets `selfEventIds`,
and ingests two replies in one synchronous body:

- run alone: both ingests return true and `selfEventIds` is unchanged;
- in the full serial run: the first ingest returns true, and immediately
  after it `selfEventIds` is empty and the second ingest returns false. The
  row from the first ingest is still the only row.

That fits the hosted app re-binding the shared repository to its signed-in
account during the first successful ingest. The simulator's app has an account
signed in; `MainView.init` builds a `NotificationsViewModel`, whose `init`
calls `repo.bind`. All three failing cases fail at exactly that point, the
first ingest after a successful one. It is the mechanism
`NotificationSubThreadSuppressionTests` documents. The active pubkey is
private, so the re-bind itself was inferred from the replaced self ids, not
read directly. The three cases are not changed in this PR.
