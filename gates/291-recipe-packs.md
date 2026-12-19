# GATE — feat/ios-recipe-packs (PR #291)

Stacked on feat/ios-planner-screen (#290) at 98df7ec, which is stacked on #289.
**Code frozen at 60f737f**, the merge of #290. This file is the only commit after it
and is the HEAD commit.

The merge conflicted in `FeatureFlags.swift` and `wisp/wispApp.swift` only. Both sides
are kept in each: the two flags, and the two test screens.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 60f737f | 2550 passed / 4 failed / 24 skipped / 2578 |
| `gate.sh --parse` | PASS, all 4 failures in `KNOWN_FAILURES` |
| `RecipePacksUITests` at 60f737f, iPhone 17 and iPad 13-inch | 10 of 10 pass on each |
| `PlannerScreenUITests` at 60f737f, iPhone 17 and iPad 13-inch | 13 of 13 pass on each |
| `RecipeGridHitAreaUITests` at 60f737f, iPhone 17 | 2 of 2 pass |
| Deliberate breaks at ee1d194, before the merge (not repeated) | 15 of 15 caught |
| Planner tests (spec R12) | no test changes against #290, all pass |
| `project.pbxproj` | no diff |

Xcode 27.2 (27B52), iOS 27.2, `-parallel-testing-enabled NO
-skipPackagePluginValidation`.

## Deliberate breaks
One at a time, against the three `RecipePack*Tests` suites. The spec requires R2, R5,
R6, T1, T4, T8, T15, T17, C2, A2 and A4.

| spec | break |
|---|---|
| R2 | Explore page lists count as packs |
| R5 | signatures aren't checked; stored ones aren't checked (two breaks) |
| R6 | every colon in an address separates fields |
| T1 | a failed load shows "no packs" |
| T4 | one relay's answer is enough |
| T8 | an unread saved list shows "no saved packs" |
| T15 | a recipe shown in a pack doesn't open |
| T17 | `relay.nostr.net` doesn't have to finish: Discover; one pack or recipe (two breaks) |
| T18 | a failed lookup of the author's relays counts as "not found" |
| C2 | a report doesn't keep the pack's address |
| A1 | a new account gets the previous account's packs |
| A2 | loads go on after an account switch |
| A4 | the author of Mine and the saved list isn't checked |

## Not checked
A device, VoiceOver by hand, or live relays. The by-hand check against web in spec
section 9 comes before the flag goes on.
