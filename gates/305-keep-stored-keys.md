# GATE — fix/ios-keep-stored-keys (PR #305)

Fixes #300. Includes main at 5fa6c69. **Code frozen at 310c8e3.** Only this file comes after it.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 310c8e3 | 2694 passed / 4 failed / 24 skipped / 2722 |
| The same at 9024a11, before the review fixes and the merge of main | 2671 passed / 4 failed / 24 skipped / 2699 |
| The same on main at afacec6 | 2659 passed / 4 failed / 24 skipped / 2687 |
| 310c8e3 against 9024a11, test by test | 23 new tests, all passing: 6 here, 17 from #307 and #308. No other result changed |
| 9024a11 against main, test by test | the only difference is this PR's first 12 tests, all passing |
| `gate.sh --parse` | PASS on all three, all 4 failures in `KNOWN_FAILURES` |
| `project.pbxproj` | no diff |

Xcode 27.3 (27C47), iPhone 17 simulator, iOS 27.3,
`-parallel-testing-enabled NO -skipPackagePluginValidation`.

Nothing else ran during the run at 310c8e3. Other work shared the Mac during the run at 9024a11: Android test runs for about 16
seconds, and from part way through, two leftover Node processes using a core each. No test
timed out.

## The review fixes
Seven deliberate breaks, each undoing one part of the fix. `KeepStoredKeysTests` fails on every one:
the account made active before the new session ends, the message shown before it ends, no cancel
check, an abandoned session left open, the current account's signer closed after the wait, the new
session saved too early, and an unreadable key treated as missing.

The tests sign in through a local relay with made-up signers, one of which never answers `logout`.
The simulator's keychain can't be locked, so the unreadable key is a damaged keychain item, plus
the keychain's "locked" and other error codes given straight to the check.

## In the app
Throwaway keys, the same UI steps on every build. The four sign-in rows were repeated at 310c8e3 with
the same results. The logging out and deleting rows were not, because their code hasn't changed.

| Steps in the app | `main` at afacec6 | This PR at 9024a11 |
|---|---|---|
| Log out of A. An unreadable account is listed first, then B with its key | Everything wiped, B's key too | Switches to B, key kept |
| Log out of A. Only an unreadable account is left | Everything wiped, its data too | Only A removed, sign-in shows |
| Delete A. Only an unreadable account is left | Everything wiped, its data too | Only A removed, sign-in shows |
| Scan B's npub with B's key on the phone | Key lost, B is watch-only | Key kept, message shows |
| Connect a signer for B with B's key on the phone | Key lost | Key kept, message shows |
| Scan the npub of an account using a signer | Marked watch-only | Signer kept, message shows |
| Sign in with the nsec of a watch-only account | Still watch-only | Full account |

Checked after each one: the accounts listed, the saved settings, the number of keychain
items, and what the Keys screen says.

Both builds had temporary changes that aren't in this PR: every relay was one on the Mac, the
website's API couldn't be reached, and scanned text went straight to the scan handler,
because the simulator has no camera. "Unreadable" was an account in the list with no key in
the keychain. The signer was `nak bunker`.

## Not checked
A phone that locks during a sign-in, tapping Cancel during the wait in the app, the "couldn't check
the keys" message on screen, (in the simulator, the Log In screen's Cancel button sits above the top of the
screen during a sign-in, so it couldn't be tapped there; this PR doesn't change its layout), a real iPhone, the camera, a real signer app, iCloud backups, a wallet, or an account deletion
the server accepts: the steps used "Delete from this device anyway".
