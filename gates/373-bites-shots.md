# GATE — feat/ios-bites-shots (PR #373)

**Code frozen at 14cf5dc.** After it comes only this file, which is the HEAD commit. `main` was at
b2eb3d1, which the branch starts from.

| gate | 14cf5dc |
|---|---|
| Build | pass |
| Full `-only-testing:wispTests` | 3186 passed / 7 failed / 24 skipped / 3217 |
| `gate.sh --parse` | PASS, all 7 in `KNOWN_FAILURES` |
| `aFullPhoneSaysSo_andLeavesNoFile` | ran on a 2 MB disk that was nearly full, and passed |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`.

The full-disk test only runs when `TEST_RUNNER_BITE_FULL_DISK` names a small, nearly full disk. In an
ordinary run it counts as one more skipped test.

## Not checked
The shots in these tests are made up. Real recordings are tried with a separate test app on two
iPhones before the camera screens are built: location, sound, flipping the camera, locking the
phone, and how long joining takes. Nothing in the app records or joins yet.
