# GATE — feat/ios-bites-player (PR #358)

**Code frozen at 5089b69.** After it comes only this file, which is the HEAD commit.

| gate | result |
|---|---|
| Build | pass the first time, no code changes needed |
| Full `-only-testing:wispTests` | 3134 passed / 7 failed / 24 skipped / 3165 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `BitePlayerTests`, `BitesFeedTests` | pass |
| Deliberate breaks, in a small package outside the app | 20 of 21 caught; the last was a line that wasn't needed, now removed |
| `project.pbxproj` | no diff |

Xcode 27.3, iPhone 17 simulator, `-parallel-testing-enabled NO -skipPackagePluginValidation`.

## Known, and fixed in the screen PR
- The four small faults from the review of this PR.
- Two tests here depend on catching a very short moment and can fail now and then:
  `aServerThatStartsOverIsFollowed_unlessTheVideoChanged` failed once in six later repeats, and
  `theSecondAddressIsTried` has the same weakness. Neither failed in the run above.

## Not checked
A real server, a real device, or how the picture looks: nothing in the app opens this code yet.
