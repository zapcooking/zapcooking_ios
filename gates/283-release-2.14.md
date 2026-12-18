# Gate 283: release 2.14

Branch `release/2.14`, cut from main at 2051c89 (the #282 merge).
**Frozen at 2269f7b.** This file is the only commit after it, and it is the
HEAD commit.

One concern: the version bump. `MARKETING_VERSION` 2.13 → 2.14 and
`CURRENT_PROJECT_VERSION` 1 → 2 at all eight configuration sites in
`project.pbxproj`:

| line | target | config |
|---|---|---|
| 1712 | ShareExtension | Release |
| 1741 | ShareExtension | Debug |
| 1901 | app | Debug |
| 1952 | app | Release |
| 1979 | Tests | Debug |
| 2005 | Tests | Release |
| 2030 | UITests | Debug |
| 2055 | UITests | Release |

The lines are `MARKETING_VERSION`; each block's `CURRENT_PROJECT_VERSION`
sits a few lines above it. Set with `sed`, not with Xcode's General tab or
agvtool.

**pbxproj:** `git diff origin/main...HEAD -- wisp.xcodeproj` is eight
`MARKETING_VERSION` and eight `CURRENT_PROJECT_VERSION` line pairs and nothing
else (16 insertions, 16 deletions). `grep -c 2.13 project.pbxproj` is 0.
Checked again after the Release build and the test build; xcodebuild did not
re-sort the file.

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
Full serial: `-parallel-testing-enabled NO -collect-test-diagnostics never
-only-testing:wispTests`.

## Results

| gate | result |
|---|---|
| Release build, `generic/platform=iOS` | BUILD SUCCEEDED |
| Test build | TEST BUILD SUCCEEDED |
| Full serial `wispTests` | 2320 / 7 / 24 / 2351 |
| pbxproj | version lines only |

The Release build ran with `CODE_SIGNING_ALLOWED=NO`: it proves the Release
configuration compiles for device, not that it signs. Nothing was archived
or uploaded.

+21 tests over 2.13's 2330: #282's eight `CookPlusRegionTests` and #280's
thirteen. **The seven failures are main's set and nothing else**, the same
names and messages as main 1138593 and #282's gate run:

- the known set: #4 `FeedRenderableTests/mentionTaggedNoteFollowsReplyGate`,
  #117 and #134 in `ColorHierarchyTests`;
- `BlockInstantHideTests/thread_swapsBlockedRepliesForThePlaceholder` (#238);
- `SafetyTests/notificationDropsReplyInBlockedSubThread`,
  `SafetyTests/notificationIngestZapJudgedByResolvedActor`,
  `SafetyTests/purgeNonWotQualifiedScrubsInMemoryItems` (#57).

Four of those are outside `KNOWN_FAILURES`, so `gate.sh --parse` prints FAIL
here as it does for main (separate PR adds them).

## Left for Seth
- Archive from Xcode and upload.
- Update App Review notes §5 (Regional differences) for #282 before submitting.
- Tag the release after merge.
