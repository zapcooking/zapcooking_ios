# GATE — fix/chat-message-login (PR #388)

On top of `main` with #349. **Code frozen at cdcb950.** After it comes only this file, which is
the HEAD commit.

## Gates
| gate | result |
|---|---|
| Build | pass |
| Chat room tests (five suites) | 58 passed / 0 failed |
| Full `-only-testing:wispTests` | 3206 passed / 5 failed / 24 skipped / 3235 |
| `gate.sh --parse` | 4 of the 5 failures are in `KNOWN_FAILURES`; the other one needs real relays (below) |
| Light check: the chat room files with stand-ins, without Xcode | 50 passed / 0 failed |
| Deliberate breaks, in the light check | 16 of 16 caught |
| `project.pbxproj` | no diff |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The suite ran in three
parts on three simulators, iOS 27.2 and iOS 27.3. The app under test couldn't reach any other
machine, and the recorded connections show none outside this Mac.

The fifth failure is `tappedCommentRendersUnderTheTrueRootWithMutedAncestors()`. It reads a real
thread from real relays, so it can't pass in this setup and counts as not run. This PR doesn't
touch threads.

## In the app, against our relay's own code on the same Mac
Made-up accounts and an empty database. A temporary test screen, not in this PR, ran the real
room code and connection. "Without" has the login step taken out of sending a message.

| action | without | with |
|---|---|---|
| Reopen the app, send a message at once | refused, 3 of 3 | works, 4 of 4 |
| Send 10 seconds later | works, 3 of 3 | works, 4 of 4 |

Three more accounts don't count: the simulator still had the room saved from an earlier run, so
the app sent no join request and the new database didn't know them. The relay answered "join this
group to participate".

## Not checked
- The live relay, and a slow connection.
- `tappedCommentRendersUnderTheTrueRootWithMutedAncestors()`, see above.
- Switching accounts on the room screens by hand. The tests cover it.
