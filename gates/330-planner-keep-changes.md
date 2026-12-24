# GATE — fix/planner-keep-changes (PR #330)

Based on `main` at 4d630a0. **Code frozen at f824fae.** This file is the only commit
after it and is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at f824fae | 2899 passed / 7 failed / 24 skipped / 2930 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `PlannerScreenUITests` at f824fae, iPhone 17 and iPad Pro 13-inch | 16 of 16 pass on each |
| Deliberate breaks | 13 of 13 caught |
| `project.pbxproj` | no diff |

Xcode 27.3 (27C47), `-parallel-testing-enabled NO -skipPackagePluginValidation`. All on
iOS 27.3, except half of the iPhone screen tests, which ran on iOS 27.2. The full suite
and the iPad screen tests ran at the same time on two simulators.

## Deliberate breaks
One at a time on f824fae, against `PlannerKeepChangesTests` and `PlannerSavingTests`
(58 tests, all passing without a break).

| break | tests that fail |
|---|---|
| a meal changed on both sides: the phone's version wins without asking | 9 |
| an edit isn't kept on the phone | 5 |
| kept changes that can't be read count as none | 1 |
| a save isn't noted before it's sent | 3 |
| "Use the other version" drops the cook's other changes too | 1 |
| counts as saved without a relay accepting it | 5 |
| a signer that said no is asked again after a restart | 1 |
| an earlier unconfirmed save can replace the newest version | 1 |
| the week can be edited before a version is chosen | 1 |
| nothing is sent when the connection returns | 1 |
| the version the edits were made on isn't kept | 2 |
| logging out leaves the changes on the phone | 1 |
| all accounts share one entry | 1 |

## Not checked
A real device, a real signer app, live relays, VoiceOver by hand, a real loss of
connection (`NWPathMonitor` itself has no test, only what happens after it reports), or a
conflict with a week edited on web or Android.

The planner is off (`FeatureFlags.mealPlannerEnabled`). Before it's switched on: #332.
