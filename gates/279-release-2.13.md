# Gate 279: release 2.13

Branch `release/2.13`, cut from main at 4e0ee92 (the #278 merge).
**Frozen at d73cd81.** This file is the only commit after it, and it is the
HEAD commit.

One concern: the version bump. `MARKETING_VERSION` 2.12.1 → 2.13 at all
eight configuration sites in `project.pbxproj` (app, ShareExtension, Tests,
UITests; Debug and Release). `CURRENT_PROJECT_VERSION` stays 1 at all eight,
as in every bump since 2.7.

**pbxproj:** `git diff origin/main...HEAD -- wisp.xcodeproj` is eight
`-MARKETING_VERSION = 2.12.1;` and eight `+MARKETING_VERSION = 2.13;` lines
and nothing else. `grep 2.12 project.pbxproj` is empty. Checked again after
the Release build and after the test build; xcodebuild did not re-sort the
file this time.

## Not changed
- `ITSAppUsesNonExemptEncryption` is `false` in `Info.plist` and in
  `ShareExtension/Info.plist`.
- The untracked `wisp.xcodeproj/xcshareddata/` folder is not committed.
- Breez SDK reads 0.29.0 in all three places: `BreezConfig.sdkVersion`, the
  pbxproj pin (`exactVersion`), and `Package.resolved` (revision 74280a9e).

## Toolchain and destination
Mac Studio, Xcode 27.2 (27B52),
`platform=iOS Simulator,id=90B23E20-BA47-4AD0-98EF-175513626A4B`
(iPhone 18 Pro, iOS 27.2), pre-booted with `ci_scripts/preboot-sim.sh`.
Same test commands as `gates/237-schedule-api-client.md`.

## Results

| gate | result |
|---|---|
| Release build, `generic/platform=iOS` | BUILD SUCCEEDED |
| Test build | TEST BUILD SUCCEEDED |
| Full serial `wispTests` | 2299 / 7 / 24 / 2330 |
| pbxproj | version lines only |

The Release build ran with `CODE_SIGNING_ALLOWED=NO`: it proves the Release
configuration compiles for device, not that it signs. Nothing was archived
or uploaded.

The full-suite counts are identical to #278's gate run (2299 / 7 / 24 / 2330).
**The seven failures are this machine's baseline and nothing else:**

- the known set: #4 `FeedRenderableTests/mentionTaggedNoteFollowsReplyGate`,
  #117 and #134 in `ColorHierarchyTests`;
- `BlockInstantHideTests/thread_swapsBlockedRepliesForThePlaceholder` (#238,
  #264);
- `SafetyTests/notificationDropsReplyInBlockedSubThread`,
  `SafetyTests/notificationIngestZapJudgedByResolvedActor`,
  `SafetyTests/purgeNonWotQualifiedScrubsInMemoryItems` (#57).

Four of those are outside `KNOWN_FAILURES`, so `gate.sh --parse` prints FAIL
here as it does for main.

No UI test suite was run; no screen changes.

## Left for Seth
- Archive from Xcode and upload.
- Tag the release after merge. There is no earlier release tag in the repo;
  the changelog baseline was the 2.12.1 bump, 30da727 (#243).
