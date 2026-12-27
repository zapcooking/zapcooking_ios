# GATE — fix/keep-draft-edits (PR #407)

**Code frozen at e34a030**, on top of #406 at 90bd057. After it comes only this file, which is the HEAD commit.

| gate | result |
|---|---|
| Build | pass |
| Full `-only-testing:wispTests`, with the two UI suites below | 3460 passed / 7 failed / 25 skipped / 3492 |
| `gate.sh --parse` | PASS, every failure is in `KNOWN_FAILURES` |
| `DraftsListScreenshotsUITests`, `ScheduledListScreenshotsUITests` | pass |
| `project.pbxproj` | no diff |

iPhone simulator, `-parallel-testing-enabled NO -skipPackagePluginValidation`.

## Known failures
`mentionTaggedNoteFollowsReplyGate`, two in `ColorHierarchyTests`, and `thread_swapsBlockedRepliesForThePlaceholder`.
Also the three `SafetyTests` of #57, which passed on #405 and #406.

## Not checked
A real iPhone, live relays or a signer app. The relays in the tests are in memory.
The editor matrix was not run: there is no iOS runner yet (#240). How text is typed isn't touched.
