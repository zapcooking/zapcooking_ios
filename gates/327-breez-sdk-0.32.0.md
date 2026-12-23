# GATE: chore/bump-breez-sdk-0.32.0 (PR #327)

**Code frozen at ee43142c.** Only this file comes after it. Based on main at b92ecd6.

**Not device-tested.** No Spark wallet has been opened and no sats moved on 0.32.0. The device
checklist is in the PR description.

| gate | result |
|---|---|
| Full serial `-only-testing:wispTests`, clean simulator | 2880 passed / 4 failed / 24 skipped / 2908 |
| `gate.sh --parse` | PASS, all 4 failures in `KNOWN_FAILURES` |
| `BreezConfigTests`, `ConversionLimitErrorTests` | pass |
| `project.pbxproj` | the SDK pin line only, `0.29.0` → `0.32.0` |
| `Package.resolved` | `breez-sdk-spark-swift` only, 74280a9 → f5bff62 (the upstream `0.32.0` tag) |

Xcode 26.6 (17F113), iPhone 17 Pro simulator, iOS 26.5, newly created and never signed in,
`-parallel-testing-enabled NO -skipPackagePluginValidation`. The tests ran just before the commit,
on the same source. `gate.sh <branch>` stops on any project file change, so only its `--parse` was
used.

## Two earlier runs failed

The same source failed twice on a simulator signed in to a real account: 2876 / 8 / 24 / 2908. Seven
were in `KNOWN_FAILURES`. The eighth was
`AppBlockedAccountsTests/aNewGroupMessageFromSomeoneElseStaysOutWhenTheyAreInTheGroup`.

It is intermittent and not from this branch. Repeating its suite:

| code | simulator | failed |
|---|---|---|
| main, b92ecd6 (SDK 0.29.0) | signed in | 6 of 40 |
| this branch | signed in | 4 of 20 |
| this branch | clean | 0 of 20 |

The test uses `DmRepository.shared` while the host app is running with its own account. Which part of
the app interferes was not established. The three `SafetyTests` entries in `KNOWN_FAILURES` (#57)
also passed on the clean simulator.
