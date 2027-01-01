# GATE — feat/ios-bites-index-at-end (PR #363)

**Code frozen at df85ef6.** After it comes only this file, which is the HEAD commit. `main` was at
b2eb3d1, which the branch starts from.

| gate | df85ef6 |
|---|---|
| Build | pass |
| `BitePlayerTests` alone | 30 of 30 passed |
| Full `-only-testing:wispTests` | 3176 passed / 7 failed / 24 skipped / 3207 |
| `gate.sh --parse` | PASS, all 7 in `KNOWN_FAILURES` |
| Six parts undone one at a time: fetching the end, starting at its block, checking that it's the same file, the last comparison, not asking a refusing server again, not skipping while it arrives | the right test failed each time, 6 of 6 |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. Two earlier runs stopped at
the unit tests: one found a real fault, corrected in 2301ca0, the other two outdated tests,
corrected in df85ef6.

## Slow connection, iPhone 17e simulator
All videos share one made-up connection. Test-only build, made-up clips and relays. Times run from
opening the clip to its picture moving.

| clip | connection | result |
|---|---|---|
| 52 MB, index at the end | 5 Mbit | plays after 1.2 s |
| 52 MB, index at the end | 20 Mbit | plays after 0.7 s |
| 17 MB, index at the end | 5 Mbit | plays after 0.7 s |
| The same 17 MB from a server that can't send parts | 5 Mbit | loading sign, the system gives up at 18 s, not skipped, plays after 28.5 s, when all of it is there |
| 52 MB loading ahead for 30 s while another clip plays | 5 Mbit | ready after 0.2 s, never failed, plays at the swipe |
| 23 MB, index in front | 5 Mbit | 1.22, 1.23 and 1.23 s, no second request |
| The same clip on `main` b2eb3d1 | 5 Mbit | 1.23, 1.23 and 1.23 s |

A fourth run on `main` isn't counted: it played the clip saved by the run before it.

## Not checked
Real clips over a real mobile connection, or a real iPhone.
