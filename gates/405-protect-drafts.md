# GATE — fix/protect-drafts (PR #405)

**Code frozen at 20b7139**, on top of `main` at 174eca8. After it comes only this file, which is the HEAD commit.

| gate | result |
|---|---|
| Build | pass |
| Full `-only-testing:wispTests`, with the two UI suites below | 3414 passed / 4 failed / 25 skipped / 3443 |
| `gate.sh --parse` | PASS, every failure is in `KNOWN_FAILURES` |
| `DraftsListScreenshotsUITests`, `ScheduledListScreenshotsUITests` | pass |
| `project.pbxproj` | no diff |

iPhone simulator, `-parallel-testing-enabled NO -skipPackagePluginValidation`.

## Known failures
`mentionTaggedNoteFollowsReplyGate`, two in `ColorHierarchyTests`, and `thread_swapsBlockedRepliesForThePlaceholder`.

## Not checked
A real iPhone, live relays or a signer app. The relays in the tests are in memory.
The editor matrix was not run: there is no iOS runner yet (#240). How text is typed isn't touched.
