# GATE — feat/ios-planner-screen (PR #290)

Stacked on feat/ios-planner-load-save (#289) at d2c83b6. **Code frozen at
1220a47.** This file is the only commit after it and is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 1220a47 | 2491 passed / 4 failed / 24 skipped / 2519 |
| `gate.sh --parse` | PASS, all 4 failures in `KNOWN_FAILURES` |
| `PlannerScreenUITests`, iPhone 17 and iPad 13-inch | 13 of 13 pass on each |
| `RecipeGridHitAreaUITests`, iPhone 17 | 2 of 2 pass |
| Deliberate breaks | 8 of 8 caught |
| `project.pbxproj` | no diff |

Xcode 27.2 (27B52), iOS 27.2, `-parallel-testing-enabled NO
-skipPackagePluginValidation`.

On the first full UI run, `testPickerClosesOnAccountSwitch` failed on both devices
and `testAsksBeforeDiscarding` on iPad. Both were problems in the tests: the
account switched before the picker was open, and on iPad the first swipe only brings
the sheet back to half height. Both pass on both devices after the fix. Only the
harness, those two tests and the screenshots changed after the breaks and the other
UI tests ran.

## Deliberate breaks
One at a time, against `PlannerScreenTests`.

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

## Not checked
A device, VoiceOver by hand, midnight passing with the app open (U13; only the date
logic is tested), a remote signer app, live relays, or opening an iOS-made week on
web or Android.
