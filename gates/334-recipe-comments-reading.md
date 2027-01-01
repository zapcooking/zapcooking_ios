# GATE — feat/ios-recipe-comments-reading (PR #334)

`main` at d0e69c8 merged in. **Code frozen at f401539.** After it come only pictures and
this file, which is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Full `-only-testing:wispTests` at f401539 | 2995 passed / 7 failed / 24 skipped / 3026 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| Deliberate breaks | 5 of 5 caught (below) |
| Simulator checks with the switch on, iPhone and iPad | pass (below) |
| `project.pbxproj` | no diff |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The suite ran in
two parts at the same time, on two simulators: 68 connection tests on iOS 27.2, the other
2958 on iOS 27.3.

## Deliberate breaks
One at a time, on #335 (bdc2246), which has the same reading code, against the three
comment suites (39 tests, all passing without a break).

| break | tests that fail |
|---|---|
| a comment counts whichever recipe it names | 3 |
| replies under a blocked comment stay | 1 |
| anyone's delete request counts | 1 |
| no relay answered, and it says there are no comments | 1 |
| the block list is dropped when the site can't be reached | 1 |

## Simulator checks
The real app with the switch on, in a local copy that was never committed, with made-up
accounts and recipes. Every relay connection and web request was sent to a relay and site on
the Mac. The app's open connections were read twice a second or more throughout, and none
went anywhere else. Numbers are the spec's tests.

- 1, 6: ten comments show and the count is 10, also after the recipe was edited.
- 7: the comments of a recipe whose id contains colons load.
- 8: "No comments yet" with a relay that answers, "Couldn't load comments." with none, and
  Try again works once relays are back.
- 11: a comment on the block list goes with its two levels of replies, and stays gone when
  the site can't be reached.
- 12: a comment deleted by its author goes and its reply stays. A stranger's delete request
  does nothing.
- 13: a photo shows in its comment. With a broken link the text stays.
- 14: a watch-only account can read and has no way to write.
- 15, the text size part: at the largest size nothing in a comment is cut off. The heading
  "Comments" and "Write a comment..." don't grow, like the rest of the recipe screen.

Pictures: `docs/screenshots/recipes/comments-*.png` and `ipad-comments*.png`.

## Not checked
A real device, live relays, VoiceOver by hand, and spec test 10 (blocked people and muted
words) in the running app: unit tests cover it.

Comments are off (`FeatureFlags.recipeCommentsEnabled`).
