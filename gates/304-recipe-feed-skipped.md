# GATE — fix/recipe-feed-skipped-recipes (PR #304)

Fixes #303. Includes #302 and main at cede29e. **Code frozen at f25d889.** Only this file comes after
it.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at f25d889 | 2751 passed / 4 failed / 24 skipped / 2779 |
| Against #302 at a68b6f9 | 35 more tests: 31 in `RecipeFeedCoverageTests`, 4 in `RecipeFeedGapTests` |
| `gate.sh --parse` | PASS, all 4 failures in `KNOWN_FAILURES` |
| UI tests: RecipeFeedSpread, RecipePacks, RecipeGridHitArea at f25d889 | 16 passed / 0 failed |
| `project.pbxproj` | no diff |

Xcode 27.3 (27C47), iPhone 17 (unit) and iPhone 18 Pro (UI) simulators, iOS 27.3,
`-parallel-testing-enabled NO -skipPackagePluginValidation`. The unit suite and the UI tests ran at the
same time, on separate simulators. No unit test timed out.

## The UI test changes
Two `RecipeFeedSpreadUITests` failed at 2ac56c8 because of the tests, not the app. One stopped
swiping before the end of the list, and one looked for a card exactly mid-screen, where there was a gap
between rows. Then the fill test was made to scroll past the first 20 cards: before that, it passed even
with the code that keeps cards in place taken out. Now it fails without that code.

## The one-hour rule
A short page while a relay was silent can miss recipes. It is now trusted for an hour, not a week,
checked at the next launch. Five deliberate breaks of that rule, all caught by its four new tests.

## Relays that ignore `until`
Their newest events no longer count towards how far a page reached. With that taken out, the new test
hangs: the feed keeps asking for pages and never settles.

## Merging main
`AppDataWipe.swift` conflicted. `forgetCoverage()` runs only in `wipeEverything()`, after
`stopLiveState()`, and not when other accounts stay on the phone: their stored recipes stay too.

## Not checked
A real iPhone, real relays, an iPad, and a real failed write to the store.
