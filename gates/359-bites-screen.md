# GATE — feat/ios-bites-screen (PR #359)

**Code frozen at 1df5947.** After it comes only this file, which is the HEAD commit. The five
steps ran at 181b992, which has `main` at 7a7d8b6 in it. 1df5947 changes only `BitesView.swift`.

| gate | 181b992 | 1df5947 |
|---|---|---|
| Build | pass | pass |
| Full `-only-testing:wispTests` | 3170 passed / 7 failed / 24 skipped / 3201 | 3170 passed / 7 failed / 24 skipped / 3201 |
| `gate.sh --parse` | PASS, all 7 in `KNOWN_FAILURES` | PASS, all 7 in `KNOWN_FAILURES` |
| Four fixes from #358's review, View recipe and the loading rule, undone one at a time | the right test failed each time, 6 of 6 | not repeated |
| Pictures: iPhone 17e and 18 Pro Max, light and dark | two faults, below | both fixed |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The screen ran in a
test-only build with a throwaway account, a made-up relay and a made-up video server.

## Checked on the simulator, at 181b992
- A stalled clip shows the loading sign after half a second and goes on when data returns. A clip
  that sends nothing is skipped after 10 to 11 seconds.
- Opening a profile or leaving Bites during a download stops it at once, and nothing loads after.
- The clip stops under the share sheet, and plays again after closing it and after Copy. Copy
  gives only the link.
- A full logout emptied the `Bites` folder: 7 clips before, none after.
- Switch off: no menu entry, no Bites requests, and sharing a recipe, an article and a post works.
- The largest text size.

## Fixed in 1df5947
In the light theme the clock and battery couldn't be read, and the clip before showed behind them.

## Known limits
- **A large clip with its index at the end of the file is skipped on a slow connection.** The
  system player gives up when it has waited about 18 seconds for the end of the file. 52 MB was
  skipped twice at 20 Mbit a second, and played after 8.5 seconds at 50. The loading sign shows
  during the wait. The fix is to fetch the end first, in a PR of its own.
- iOS can say the share sheet has closed when an action inside it ends, and then the clip may play
  behind it. It didn't happen with a cancelled reminder. The simulator has no Messages.

## Not checked
VoiceOver, real relays, a phone that is really full, or a real iPhone.
