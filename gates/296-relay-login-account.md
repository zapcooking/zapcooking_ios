# GATE — fix/ios-relay-login-account (PR #296)

Fixes #294. Branched from main at c8b735f. **Code frozen at 4004b27.** Only this
file changes after it.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 4004b27 | 2659 passed / 4 failed / 24 skipped / 2687 |
| `gate.sh --parse` | PASS, all 4 failures in `KNOWN_FAILURES` |
| Deliberate breaks, see round three | 30 of 30 caught |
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
| mute list: opened after a switch |
| mute list: loses its account |
| messages: not checked for a switch |
| messages: not checked for a stop |
| notifications: not checked for a switch |
| notifications: not checked for a stop |
| extended network: loses its account |
| notifications: late own notes are saved |
| notifications: late backfill is saved |
| notifications: a late backfill is asked for |
| notifications: late ended polls are saved |
| notifications: another account's saved notes stay |

## Review round two
At 9c8bac7, startup work that was still waiting on a lookup could open its request after
a switch. The seven breaks from "mute list: opened after a switch" put that back, one at a time, and the startup tests in
`RelayLoginTests` catch each one. They weren't run against 9c8bac7 itself: they need the
`AccountRequests` the fix adds, to hold an answer back.

`MissingProfileWatcher` now drops a lookup that ends after a switch. That check has no test.

An earlier run, at 363c75e, had one failure, `closedAuthRequired_replaysOnlyAfterAcceptance`. The Mac
slept for 4 minutes during that test, and its deadline uses the clock. It passed 5 of 5
right after, and in every full run since.

## Review round three
At 550693b, an answer for A's own notes that arrived after a switch was saved as B's, and
B's requests then listed A's notes. The account is now checked after the waits, before
anything is saved, in `refreshSelfEventIds`, `backfillRecent` and `scanForEndedPolls`. The
last five breaks take those checks and the cleanup out, one at a time.

The cleanup drops a saved id when the stored note has another author. B's first request
after the update can still list A's notes once, and ids whose notes aren't on the phone stay.

The first full run, at 0defe0b, had one new failure,
`notifications_lateAnswers_arentSavedForTheNewAccount`. A deliberate break had left a note
in the simulator's store, and every run after it loaded that note. The test failed alone on
unchanged code, then passed once it cleared the store first. Only that cleanup changed
after 0defe0b, so breaks 1 to 22 count from there. The last eight and the full suite were
run again at 4004b27.

## Not checked
A device, a real signer app, live relays, or a switch in the running app. No screen tests
ran: no screen changed, and their harness doesn't open `MainView`.
