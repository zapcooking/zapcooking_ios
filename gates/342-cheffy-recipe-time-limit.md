# GATE — fix/cheffy-recipe-time-limit (PR #342)

`main` at 16d1b1a merged in. **Code frozen at 18dc361.** After it comes only this file, which
is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Build | pass the first time |
| `MealPlanRecipeSourceTests` | 15 passed / 0 failed, 5 of them new |
| Full `-only-testing:wispTests` | 3041 passed / 7 failed / 24 skipped / 3072 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `CheffyPlanUITests`, iPad Pro 13-inch | 10 of 10 pass |
| Deliberate breaks | 6 of 6 caught (below) |
| `project.pbxproj` | no diff |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`.

## Deliberate breaks
One at a time, against `MealPlanRecipeSourceTests`. They ran at aedf6c6, before the last
`main` came in. That merge changed neither `MealPlanRecipeSource` nor its tests.

| break | tests that fail |
|---|---|
| no limit for the whole load | 2 |
| each group may wait the full 8 seconds | 1 |
| being cut short isn't reported | 2 |
| recipes that arrived are thrown away | 1 |
| the saved lists load after the relay list, not at the same time | 2 |
| recipes that relays did answer for count as not loaded | 1 |

## Known limit
With one silent relay, each group of 8 takes about 3 seconds, so about 48 of 64 saved
recipes load within the 16 seconds. Cheffy gets at most 48 recipes per plan.

## Not checked
A real device, live relays, or a real answer from the server. The times come from fake
relays and a test clock. No screen changes, so no new pictures. Plan with Cheffy stays off
(`FeatureFlags.cheffyMealPlanEnabled`).
