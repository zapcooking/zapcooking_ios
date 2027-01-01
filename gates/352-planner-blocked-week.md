# GATE — fix/planner-dropped-change (PR #352)

`main` at f1ac6f5 merged in. **Code frozen at 1177422.** After it comes only this file, which
is the HEAD commit.

| gate | result |
|---|---|
| Build | pass the first time, no code changes needed |
| Full `-only-testing:wispTests` | 3045 passed / 7 failed / 24 skipped / 3076 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `PlannerScreenUITests`, iPhone 17 and iPad Pro 13-inch | 16 of 16 pass on each |
| `LogoutQuestionUITests`, iPhone 17 and iPad Pro 13-inch | 6 of 6 pass on each |
| Deliberate breaks | 7 of 7 caught (below) |
| `project.pbxproj` | no diff |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The screen tests ran
as four runs side by side, one per simulator.

## The screen tests ran offline, with a local edit
The first screen run, one logout test, connected to public relays: the test screen shows the
app's real drawer, which looks up the account's status line. It only reads, and the account is
made up. That run isn't counted.

For the counted runs, an edit that isn't in this PR kept the two test screens offline. It skips
the startup requests (`wispApp.swift`) and that lookup (`SidebarDrawerView.swift`). Checking the
app's connections up to five times a second then found none in any of the four runs. The unit
tests and the breaks ran on the committed code, where the app's usual startup requests still go
out.

## Deliberate breaks
One at a time, against the 113 tests in `UnsavedLogoutTests`, `PlannerKeepChangesTests`,
`PlannerSavingTests`, `PlannerScreenTests` and `MealPlanRecipeSourceTests`. All 113 pass
without a break.

| break | tests that fail |
|---|---|
| the change is thrown away, as before | 4 |
| the blocked week can be edited | 2 |
| the notice comes back after it's closed | 1 |
| tapping Save says nothing | 1 |
| the week stays blocked when a usable version arrives | 1 |
| the change isn't kept on the phone | 3 |
| a few recipes that didn't load aren't mentioned | 1 |

## Not checked
A real device, a real signer app, live relays, a real loss of connection, or a real server
answer. No screen test shows a blocked week with the cook's unsent change; that's only in unit
tests. The planner and Plan with Cheffy stay off.
