# GATE — fix/keep-unreadable-list-entries (PR #360)

**Code frozen at 8d0a469**: f610250 with `main` at b2eb3d1 merged in. No conflicts, and no file
changed on both sides. After it come only the pictures and this file, which is the HEAD commit.

| gate | result |
|---|---|
| Build | pass the first time |
| Full `-only-testing:wispTests` | 3190 passed / 7 failed / 24 skipped / 3221 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `ListPrivatePartTests` | pass |
| `ListRefusalScreenshotsUITests` | 2 of 2 pass |
| Deliberate breaks, in a small package outside the app | 24 of 24 caught: 23 at 69ccf3b, 1 at f610250, which adds only its test |
| `project.pbxproj` | no diff |

Xcode 27.3, iPhone 17 simulator, `-parallel-testing-enabled NO -skipPackagePluginValidation`.

## Pictures
`docs/screenshots/lists/`: the first message in light and dark, at the normal and the largest text
size. At the largest size the message is longer than the alert and scrolls; OK stays in view.
The second message uses the same alert and has no picture.

## Known
- An edit that waits for the relays or the signer app shows nothing meanwhile (#361).
- A deleted list can come back (#362). Not new, and not changed here.

## Not checked
Real relays, a real signer app, or a real device.
