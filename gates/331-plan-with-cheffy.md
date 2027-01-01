# GATE — feat/ios-plan-with-cheffy (PR #331)

Contains #330 at 71bdb1b, which merges first. **Code frozen at 31c0672.** This file is the
HEAD commit and the only change after it.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 31c0672 | 2967 passed / 7 failed / 24 skipped / 2998 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `CheffyPlanUITests` at 31c0672, iPhone 17 and iPad Pro 13-inch | 10 of 10 pass on each |
| `PlannerScreenUITests` at 31c0672, same simulators | 16 of 16 pass on each |
| Deliberate breaks | 7 of 7 caught |
| `project.pbxproj` | no diff |

Xcode 27.3 (27C47), `-parallel-testing-enabled NO -skipPackagePluginValidation`. The
iPhone screen tests ran on iOS 27.2, everything else on iOS 27.3. Three simulators ran at
the same time.

In two earlier rounds, `testConsent` failed (on both devices, then on iPad only), and
`testLargestText` failed once on iPad. Both were problems in the tests: a fast swipe left
the field behind the sheet's title or the button at the bottom. The tests now scroll in
small steps and check that the field is between the two.

## Deliberate breaks
One at a time at 31c0672, against the six unit test suites for this feature (65 tests).

| spec | break | tests that fail |
|---|---|---|
| C24 | "Fill empty slots" replaces meals | 3 |
| C13 | recipes that couldn't be loaded count as none found | 1 |
| C15 | `zapcooking-breakfast` loses its prefix | 1 |
| C21 | the phone doesn't check that a recipe fits the meal | 1 |
| C20 | recipes with the same score come in reverse order | 3 |
| C8 | any 403 shows the members message | 1 |
| #330 | a plan can be added before a version is chosen | 1 |

The spec's break for C20 was to remove the tie-breaker. The order of ties is reversed
instead, because Swift's sort may keep it by itself and hide the break.

## Not checked
A real device, a real signer app, live relays, a real answer from the server, VoiceOver by
hand, or a plan opened on web or Android.

Both flags are off. Before `cheffyMealPlanEnabled` is switched on: Seth's approval of the AI
consent text and the allergy warning, one real plan checked on web and Android, and
everything the planner itself needs (#332, #337).
