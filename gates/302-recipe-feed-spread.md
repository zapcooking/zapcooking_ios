# GATE — feat/recipe-feed-author-spread (PR #302)

Includes main at cede29e. **Code frozen at a68b6f9.** Only this file comes after it.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at a68b6f9 | 2716 passed / 4 failed / 24 skipped / 2744 |
| Against the last recorded run of main's code (310c8e3, 2722 tests) | 22 more tests: `RecipeFeedSpreadTests` |
| `gate.sh --parse` | PASS, all 4 failures in `KNOWN_FAILURES` |
| UI tests: RecipeFeedSpread, RecipePacks, RecipeGridHitArea | 15 passed / 0 failed |
| `project.pbxproj` | no diff |

Xcode 27.3 (27C47), iPhone 17 (unit) and iPhone 18 Pro (UI) simulators, iOS 27.3,
`-parallel-testing-enabled NO -skipPackagePluginValidation`. The unit suite and the UI tests ran at the
same time, on separate simulators. No unit test timed out.

## Found by the UI tests
The grid could miss a change made while nothing was loading, such as a recipe published or deleted. The
view model stopped at a counter SwiftUI didn't watch once the order was up to date. Fixed in a68b6f9.
`changeWhileIdle_redrawsTheGrid` and two of the UI tests fail without the fix.

## Not checked
A real iPhone, real relays, an iPad, and scrolling with VoiceOver. The UI tests use the real Recipes tab
over a made-up catalog.
