# GATE — fix/ios-closing-inbox-relay (PR #312)

**Code frozen at 81900e02.** Only this file comes after it. Based on main at 1e6c3e1.

| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 81900e02 | 2785 passed / 7 failed / 24 skipped / 2816 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| UI tests: InboxNotice, at 7d5e0737; the screen code is unchanged since | 4 passed / 0 failed |
| `project.pbxproj` | no diff |

Xcode's iPhone 17 simulator, `-parallel-testing-enabled NO -skipPackagePluginValidation`.

Twenty-three deliberate breaks at 81900e02, one at a time. `InboxMoverTests` failed on 22 and
`RelayLoginTests` on the one about a declined login.

The moves in the running app, and what wasn't tested, are in the PR description.
