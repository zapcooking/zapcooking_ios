# GATE — fix/planner-logout-question (PR #341)

Contains #340 at 32f70e5, which is merged. **Code frozen at 4d1e01d.** After it come only the
pictures and this file, which is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Build | pass the first time |
| Full `-only-testing:wispTests` | 3036 passed / 7 failed / 24 skipped / 3067 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `LogoutQuestionUITests`, iPhone 17 and iPad Pro 13-inch | 6 of 6 pass on each |
| Deliberate breaks | 7 of 7 caught (below) |
| `project.pbxproj` | no diff |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The full suite ran
on the same app and unit test code as 4d1e01d. After it, only a drag in a screen test changed.

## Found and fixed in this turn
- At the largest text size, the title and the buttons grew but the explanation stayed small.
  Now all of it grows, and the screen test checks that.
- With that text, "Delete and sign out" was below the edge of the iPhone screen after a
  failed save. The sheet is now as tall as its text. The screen test checks this too.

## Deliberate breaks
One at a time, against `UnsavedLogoutTests`.

| break | tests that fail |
|---|---|
| it logs out although changes weren't saved | 4 |
| the planner isn't stopped before logging out | 3 |
| changes that can't be read count as none | 1 |
| a signer that said no isn't asked again | 1 |
| another account's changes count | 1 |
| it logs out by itself once saved | 2 |
| Stay signed in is ignored while it saves | 1 |

## Not checked
A real device, a real signer app, live relays, VoiceOver by hand, or a real logout with
unsaved meals. The screen tests use a made-up account and made-up changes. Deleting an
account doesn't ask about unsaved meals. The planner stays off
(`FeatureFlags.mealPlannerEnabled`).
