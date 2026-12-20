# GATE — fix/ios-keep-stored-keys (PR #305)

Fixes #300. Branched from main at afacec6. **Code frozen at 9024a11.** Only screenshots
and this file come after it.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 9024a11 | 2671 passed / 4 failed / 24 skipped / 2699 |
| The same on main at afacec6 | 2659 passed / 4 failed / 24 skipped / 2687 |
| Test by test against main | the only difference is this PR's 12 tests, all passing |
| `gate.sh --parse` | PASS on both, all 4 failures in `KNOWN_FAILURES` |
| `project.pbxproj` | no diff |

Xcode 27.3 (27C47), iPhone 17 simulator, iOS 27.3,
`-parallel-testing-enabled NO -skipPackagePluginValidation`.

Other work shared the Mac during the run at 9024a11: Android test runs for about 16
seconds, and from part way through, two leftover Node processes using a core each. No test
timed out.

## In the app
Throwaway keys, the same UI steps on both builds.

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
A real iPhone, the camera, a real signer app, iCloud backups, a wallet, or an account deletion
the server accepts: the steps used "Delete from this device anyway".
