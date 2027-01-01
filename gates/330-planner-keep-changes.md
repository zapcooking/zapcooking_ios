# GATE — fix/planner-keep-changes (PR #330)

Based on `main` at 4d630a0. **Code frozen at ee5e3db.** This file is the HEAD
commit and the only change after it.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at ee5e3db | 2902 passed / 7 failed / 24 skipped / 2933 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `PlannerScreenUITests` at ee5e3db, iPhone 17 and iPad Pro 13-inch | 16 of 16 pass on each |
| Deliberate breaks | 17 of 17 caught, 9 of them on the commit before (below) |
| `project.pbxproj` | no diff |

Xcode 27.3 (27C47), `-parallel-testing-enabled NO -skipPackagePluginValidation`. The
iPhone screen tests ran on iOS 27.2, everything else on iOS 27.3. The full suite and both
sets of screen tests ran at the same time on three simulators.

An earlier round at f824fae passed too, but Auditor then found two ways another device's
meals could still be lost: an edit that had lost to the newer version came back with the
choice about another meal, and a late save from the phone replaced the whole week. Both
were fixed at b7cc2d2. Auditor's second review found a third: closing the app while it
asks forgot the version it asked about. That's fixed at ee5e3db. Each fix has a test.

## Deliberate breaks
One at a time, against `PlannerKeepChangesTests` and `PlannerSavingTests`
(61 tests, all passing without a break).
Those marked * ran at ee5e3db, the rest at b7cc2d2. In between, only keeping and restoring
the version the cook is asked about changed.

| break | tests that fail |
|---|---|
| a meal changed on both sides: the phone's version wins without asking * | 11 |
| an edit isn't kept on the phone | 5 |
| kept changes that can't be read count as none | 1 |
| a save isn't noted before it's sent * | 4 |
| "Use the other version" drops the cook's other changes too | 1 |
| counts as saved without a relay accepting it | 6 |
| a signer that said no is asked again after a restart | 1 |
| an earlier unconfirmed save can replace the newest version * | 2 |
| the week can be edited before a version is chosen | 1 |
| nothing is sent when the connection returns | 1 |
| the version the edits were made on isn't kept * | 3 |
| logging out leaves the changes on the phone | 1 |
| all accounts share one entry | 1 |
| an edit that lost to the newer version stays in the choice * | 1 |
| a late save from the phone is taken in whole * | 1 |
| any old save counts as a late one * | 1 |
| the version the cook is asked about isn't kept * | 1 |

## Not checked
A real device, a real signer app, live relays, VoiceOver by hand, a real loss of
connection (`NWPathMonitor` itself has no test, only what happens after it reports), or a
conflict with a week edited on web or Android.

The planner is off (`FeatureFlags.mealPlannerEnabled`). Before it's switched on: #332.
