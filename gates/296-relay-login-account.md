# GATE — fix/ios-relay-login-account (PR #296)

Fixes #294. Branched from main at c8b735f. **Code frozen at 2a687ff.** This file is the
only commit after it and is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 2a687ff | 2652 passed / 4 failed / 24 skipped / 2680 |
| `gate.sh --parse` | PASS, all 4 failures in `KNOWN_FAILURES` |
| Deliberate breaks at 2a687ff | 18 of 18 caught |
| `project.pbxproj` | no diff |

Xcode 27.2 (27B52), iPhone 17 simulator, iOS 27.2,
`-parallel-testing-enabled NO -skipPackagePluginValidation`.

## Failing first
Against the old code at c8b735f, on a local WebSocket relay, 3 of 3 failed as #294 says:
- B logged in on the connection that carried A's save.
- A's login was sent after the switch, once its signer answered.
- B's request went out on a connection logged in as A.

`RelayLoginTests` covers the same three against the new code. Its calls differ, because
the old global hooks are gone.

## Deliberate breaks
One at a time, against `RelayLoginTests`, `GroupRelayAuthTests` and `PlannerSavingTests`.

| break |
|---|
| any active login answers (the old behavior) |
| not checked again after signing |
| a login left from before the switch still answers |
| the account on screen answers for any save |
| a gift wrap's sender is ignored |
| accounts share a connection |
| unused connections stay open at a switch |
| used ones stay open when their request ends |
| a switch closes connections still in use |
| the old request stays open when its id is used again |
| work forgets its account at a switch |
| group relays: not checked before signing |
| group relays: not checked after signing |
| group relays: accounts share a connection |
| recovery: not checked before signing |
| recovery: not checked after signing |
| planner loads lose their account |
| planner saves lose their account |

## Not checked
A device, a real signer app, live relays, or a switch in the running app. No screen tests
ran: no screen changed, and their harness doesn't open `MainView`.
