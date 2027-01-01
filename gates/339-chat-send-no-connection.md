# GATE — fix/chat-send-no-connection (PR #339)

`main` at 2c45bb1 merged in. **Code frozen at 012573c.** After it comes only this file,
which is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Build | pass, no code changes needed |
| `GroupSendWithoutConnectionTests`, `GroupRelayAuthTests` | 17 passed / 0 failed |
| `FreshRelayClientTests`, `LazarusRelayClientTests` | pass, after one timing failure (below) |
| Full `-only-testing:wispTests` | 3016 passed / 7 failed / 24 skipped / 3047 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| Deliberate breaks | 7 of 7 caught (below) |
| `FreshRelayClientLiveTests`, reading only | 1 passed |
| `project.pbxproj` | no diff |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The suite ran in
two parts at the same time, on two simulators: 68 connection tests on iOS 27.2, the other
2979 on iOS 27.3.

**One failure that didn't come back.** In the first run of the four suites,
`FreshRelayClientTests` "silence: the timeout restarts with every event" timed out. It
waits 250 ms between events with a 400 ms limit, in real time. It then passed 10 repeats in
a row and the full suite. This PR changes neither that test nor `FreshRelayClient`, but the
fake socket it uses did change. The cause wasn't traced; a busy Mac is the likely one.

**The real Fresh relay** uses the changed socket. It answered 25 requests with no event
rejected. The test fails if anything but `REQ` or `CLOSE` goes out.

## Deliberate breaks
One at a time, against `GroupSendWithoutConnectionTests` and `GroupRelayAuthTests`.

| break | tests that fail |
|---|---|
| the message goes out before the connection is open | 2 |
| a connection that failed to open still gets the message | 1 |
| a message given up on goes out later | 1 |
| "never sent" is reported as "no answer" | 1 |
| "no answer" is reported as "never sent" | 1 |
| having no socket is reported as "no answer" | 1 |
| the real socket doesn't say that it failed to open | 1 |

## Not checked
- The chat room in the running app, on a simulator or a phone.
- The real chat relay. `GroupRelayAuthLiveTests` wasn't run, because it signs in there with
  an account.
