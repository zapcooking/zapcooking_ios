# GATE — fix/remember-deleted-comments (PR #343)

`main` at d4c3ebe merged in. **Code frozen at 20ccf32.** After it comes only this file,
which is the HEAD commit.

| gate | result |
|---|---|
| Build | pass, no code changes needed |
| Comment tests (`wispTests/RecipeComments`) | 45 passed / 0 failed |
| Full `-only-testing:wispTests` | 3043 passed / 7 failed / 24 skipped / 3074 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| Deliberate breaks | 4 of 4 caught (below) |
| `project.pbxproj` | no diff |

Comments stay switched off. `-parallel-testing-enabled NO -skipPackagePluginValidation`. The
suite ran in two parts at the same time, on two simulators: 68 connection tests, and the
other 3006.

## Deliberate breaks
One at a time, against `RecipeCommentsViewModelTests` (15 tests).

| break | tests that fail |
|---|---|
| the ids aren't saved on the phone | 2 |
| anyone's delete request counts | 2 |
| a comment deleted on this phone isn't remembered | 1 |
| the oldest ids are kept instead of the newest | 1 |

## Not checked
The running app. This is only in unit tests.
