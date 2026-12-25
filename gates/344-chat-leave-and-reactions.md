# GATE — fix/chat-leave-and-reactions (PR #344)

`main` at d4c3ebe merged in. **Code frozen at 174516d.** After it comes only this file,
which is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Build | pass the first time |
| `GroupLeaveAndReactionTests`, `GroupSendWithoutConnectionTests`, `GroupRelayAuthTests` | 31 passed / 0 failed |
| Full `-only-testing:wispTests` | 3055 passed / 7 failed / 24 skipped / 3086 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `LeaveGroupUITests`, iPhone 17 | 2 passed / 0 failed |
| Deliberate breaks | 15 of 15 caught (below) |
| `project.pbxproj` | no diff |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The suite ran in two
parts at the same time, on two simulators: 68 connection tests on iOS 27.2, the other 3018 on
iOS 27.3.

## Found and fixed in this turn
- The error and its button were kept in `GroupRoomViewModel`, which `MessagesView` makes again
  whenever it redraws, so they could disappear. Found by reading, not seen happening. Room info
  now holds them itself (`GroupLeaving`), for one visit. The screen test redraws every second.
- The watch-only test failed in the first full run. The test was wrong: its made-up account
  lacked the flag that the app sets for a watch-only account.

## Deliberate breaks
One at a time, against `GroupLeaveAndReactionTests` and `GroupSendWithoutConnectionTests`.

| break | tests that fail |
|---|---|
| no connection counts as having left | 3 |
| a refusal before the login removes the group | 1 |
| a refusal after the login keeps it | 1 |
| every refusal keeps it | 1 |
| a watch-only account can't remove a group | 1 |
| a reaction that wasn't sent stays | 2 |
| a reaction that was there before is lost | 1 |
| other people's reactions are lost | 1 |
| a real socket never says that it opened | 1 |
| the button is always offered | 1 |
| the button is never offered | 2 |
| a group can be removed without a failed leave | 1 |
| the button does nothing | 1 |
| the button asks the relay again | 1 |
| a failed leave removes the group | 2 |

## Not checked
- A phone, and the real chat relay. Its answers come from reading its code.
- The whole way from the list of rooms to Room info. The screen test opens the real Room info
  directly, with a made-up group on a relay that can't be reached.
- Reactions on screen: no screen sends one.
