# GATE — feat/ios-nourish-scoring (PR #292)

Based on main at 6fb9fcc. **Code frozen at 6e86099.** After it come only the
screenshots and this file, which is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 6e86099 | 2458 passed / 4 failed / 24 skipped / 2486 |
| `gate.sh --parse` | PASS, all 4 failures in `KNOWN_FAILURES` |
| `NourishScoringUITests` at 6e86099, iPhone 17 and iPad 13-inch | 5 of 5 pass on each |
| Deliberate breaks at 6e86099 | 13 of 13 caught |
| `project.pbxproj` | no diff |

Xcode 27.2 (27B52), iOS 27.2, `-parallel-testing-enabled NO
-skipPackagePluginValidation`.

## Deliberate breaks
One at a time, against the four suites in `NourishScoringTests.swift`. The spec
requires N6, N13, N14, N15 and N20.

| spec | break |
|---|---|
| N1 | the flag is ignored |
| N6 | no answer from pantry counts as no score |
| N13 | any 403 shows the members message |
| N14 | scaled ingredients are sent |
| N15 | the content is trimmed before hashing |
| N19 | an answer without scores makes a card of zeros |
| N20 | Try again doesn't read pantry |
| N21 | Try again sends when pantry is silent |
| N22 | a second tap starts another request (caught by a test crash) |
| N24 | the account isn't checked after a wait; on Allow (caught by a test crash); after signing (three breaks) |
| N25 | everyone is asked for consent again with both flags off |

## Not checked
A real score, a device, a remote signer app, or VoiceOver by hand. N1 (the page with
the flag off) and N27 (what VoiceOver says) are tested in code only. The consent
sheet's new wording hasn't been seen on screen, because the sheet shows it only with
the flag on. One real score with a throwaway member account and recipe comes before
the flag goes on, with Seth's go-ahead.
