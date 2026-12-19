# GATE — feat/ios-planner-screen (PR #290)

Stacked on feat/ios-planner-load-save (#289) at 81f399c. **Code frozen at
05229e0.** This file is the only commit after it and is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 05229e0 | 2501 passed / 4 failed / 24 skipped / 2529 |
| `gate.sh --parse` | PASS, all 4 failures in `KNOWN_FAILURES` |
| `PlannerScreenUITests` at 05229e0, iPhone 17 and iPad 13-inch | 13 of 13 pass on each |
| `RecipeGridHitAreaUITests` at 1220a47, iPhone 17 (not repeated) | 2 of 2 pass |
| Deliberate breaks | 9 of 9 caught |
| `project.pbxproj` | no diff |

Xcode 27.2 (27B52), iOS 27.2, `-parallel-testing-enabled NO
-skipPackagePluginValidation`.

The full suite ran twice at 05229e0. The first run had one more failure,
`FreshRelayClientTests/timeoutRestartsPerEvent`, which fails when a 0.25 s wait takes
over 0.4 s. Another app was using about 9 CPU cores at the time. This branch doesn't
touch that code, and the test passed in the second run and on #289.

In the earlier round at 1220a47, on the first full UI run, `testPickerClosesOnAccountSwitch` failed on both devices
and `testAsksBeforeDiscarding` on iPad. Both were problems in the tests: the
account switched before the picker was open, and on iPad the first swipe only brings
the sheet back to half height. Both pass on both devices after the fix. Only the
harness, those two tests and the screenshots changed after the breaks and the other
UI tests ran.

## Deliberate breaks
The first eight ran one at a time at 1220a47, against `PlannerScreenTests`. The last
ran at 05229e0, against `PlannerSocketTests`.

| spec | break |
|---|---|
| U3 | watch-only accounts get the tab |
| U6 | a plan disappears while trying again |
| U11 | a failed save only shows on its own week |
| U12 | today is marked in every week |
| U14 | "couldn't load" shows as "no saved recipes" |
| U16 | another account's lists are used |
| U18 | "Saved" is announced every time |
| 3.2.7 | a load that no relay confirmed is trusted |
| 3.2.7 | a relay that finishes twice counts as two |

## Not checked
A device, VoiceOver by hand, midnight passing with the app open (U13; only the date
logic is tested), a remote signer app, live relays, or opening an iOS-made week on
web or Android.
