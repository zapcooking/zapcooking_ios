# GATE — feat/ios-bites-feed-data (PR #357)

**Code frozen at 4f53aff**, branched from `main` at b75752a. After it comes only this file, which
is the HEAD commit.

| gate | result |
|---|---|
| Build | pass the first time, no code changes needed |
| Full `-only-testing:wispTests` | 3113 passed / 7 failed / 24 skipped / 3144 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `BiteRulesTests`, `HiddenBitesListTests`, `BitesFeedTests`, `PoolBiteRelaysTests` | pass |
| Deliberate breaks, in a small package outside the app | 16 of 17 caught |
| `project.pbxproj` | no diff |

Xcode 27.3, iPhone 17 simulator, `-parallel-testing-enabled NO -skipPackagePluginValidation`.
The break no test catches removes a shortcut in `copies(of:)`: the check after it gives the same
answer, only slower.

## Known, and fixed in the player PR before Bites can be switched on
- A clip that joins the hidden list can stay on screen when no relay ever finished an answer.
- A relay that ignores `until` and repeats a full page is asked again for as long as more clips
  are wanted.

## Not checked
Live relays, the website's real hidden list, or a real device. Nothing in the app opens this
code yet, so there is no screen to test.
