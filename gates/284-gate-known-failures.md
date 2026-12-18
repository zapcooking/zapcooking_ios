# Gate 284: gate.sh known failures (#238, SafetyTests trio #57)

Branch `chore/gate-known-failures`, cut from main at 2051c89.
**Frozen at 69f61dd.** This file is the only commit after it, and it is the HEAD
commit. Closes #264.

One concern: `ci_scripts/gate.sh` `KNOWN_FAILURES` gains four entries, each
with its open issue and a "remove when it closes" line:

- `BlockInstantHideTests/thread_swapsBlockedRepliesForThePlaceholder` (#238)
- `SafetyTests/notificationDropsReplyInBlockedSubThread` (#57)
- `SafetyTests/notificationIngestZapJudgedByResolvedActor` (#57)
- `SafetyTests/purgeNonWotQualifiedScrubsInMemoryItems` (#57)

The old "Retired 2026-09-20" comment for the trio is replaced with why
they're back: they fail on the Mac Studio, not only on MacinCloud.

## Gates
| gate | result |
|---|---|
| `sh -n ci_scripts/gate.sh` | syntax OK |
| `--parse` main 1138593 bundle (2299 / 7 / 24 / 2330) | **PASS**, 7/7 known (was FAIL, 4 NEW) |
| `--parse` release/2.14 2269f7b bundle (2320 / 7 / 24 / 2351) | **PASS**, 7/7 known (was FAIL, 4 NEW) |
| Override `GATE_KNOWN_FAILURES=<#4 only>` on the same bundle | FAIL, 6 outside the set (the override still works) |
| Files changed | `ci_scripts/gate.sh` and this file only; no pbxproj, no app code |

No build or test run: the change is to the parser's list only, and both
bundles were produced today on the Mac Studio (Xcode 27.2, iPhone 18 Pro
iOS 27.2, preboot + full serial `-parallel-testing-enabled NO`).

## Issues
- #238 was already open, with the failure output, so no new issue was filed.
- #57's text says the trio fails only on MacinCloud. It now fails on the
  Studio on every full serial run from f7aa6e2 (2026-12-05) to 2051c89
  (2026-12-18). Its scope should be updated (Seth's call).
