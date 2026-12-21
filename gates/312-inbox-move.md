# GATE — fix/ios-closing-inbox-relay (PR #312)

**Code frozen at 7d5e0737.** Only this file comes after it. Based on main at 1e6c3e1.

| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 7d5e0737 | 2776 passed / 7 failed / 24 skipped / 2807 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| UI tests: InboxNotice, same screen code | 4 passed / 0 failed |
| `project.pbxproj` | no diff |

Xcode's iPhone 17 simulator, `-parallel-testing-enabled NO -skipPackagePluginValidation`.

Fourteen deliberate breaks at 7d5e0737, one at a time. `InboxMoverTests` failed on 13 and
`RelayLoginTests` on the one about a declined login.

The moves in the running app, and what wasn't tested, are in the PR description.
