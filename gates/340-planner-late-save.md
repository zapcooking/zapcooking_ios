# GATE — fix/planner-late-save (PR #340)

`main` at 273fa11 merged in. **Code frozen at c5f0b21.** After it comes only this file,
which is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Build | pass, after one fix: a call in `PlannerStore` still used the old name `event:` |
| Full `-only-testing:wispTests` | 3020 passed / 7 failed / 24 skipped / 3051 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `PlannerScreenUITests`, iPhone 17 and iPad Pro 13-inch | 16 of 16 pass on each |
| Deliberate breaks | 9 of 9 caught (below) |
| `project.pbxproj` | no diff |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The screen tests
ran at e9247fc. The only change after it is one new test.

## Deliberate breaks
One at a time, against `PlannerKeepChangesTests` and `PlannerSavingTests` (65 tests, all
passing without a break).

The first round, at e9247fc, didn't catch the one marked *. With #340 the phone finds the
other device's version on the relays again, so the old test passed without the kept copy.
The copy still matters when the app is reopened without a connection. That now has a test,
`choiceAfterReopeningOffline`, which catches it at c5f0b21.

| break | tests that fail |
|---|---|
| an edit isn't kept on the phone | 5 |
| a save isn't noted before it's sent | 7 |
| a late save from the phone can replace the newest version | 3 |
| the version the edits were made on isn't kept | 5 |
| a late save from the phone is taken in whole | 1 |
| the version the cook is asked about isn't kept * | 1 |
| the phone's own late save hides the other device's version (#337) | 3 |
| the phone's own save replaces the copy on the phone | 1 |
| a save that did arrive is sent again | 2 |

The breaks of #330 whose code didn't change here weren't repeated.

## Known limit
If the hidden version was made by a newer app, or can't be read, the phone doesn't
overwrite it and says the change was dropped. The phone's own save is still the newest on
that relay, so a later refresh shows it.

## Not checked
A real device, a real signer app, live relays, or a real loss of connection. No screen
changes, so no new pictures. The planner stays off (`FeatureFlags.mealPlannerEnabled`).
