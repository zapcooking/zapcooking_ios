# GATE — feat/ios-recipe-comments-sending (PR #335, on top of #334)

#334's gate commit merged in. **Code frozen at cf84074.** After it come only pictures and
this file, which is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Full `-only-testing:wispTests` at cf84074 | 3010 passed / 7 failed / 24 skipped / 3041 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| Deliberate breaks | 9 of 9 caught (below) |
| Simulator checks with the switch on, iPhone | pass (below) |
| `project.pbxproj` | no diff |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The suite ran in
two parts at the same time, on two simulators: 68 connection tests on iOS 27.2, the other
2973 on iOS 27.3.

## Found by the simulator checks
"Your comment wasn't sent. Your text is still here." was under the preview, behind the
keyboard, so a failed comment looked as if nothing had happened. At 2a2e5a9 it moved to a
strip above Publish, and VoiceOver is told when it appears. Only a recipe comment gets the
strip. Other errors in the composer stay where they were.

## Deliberate breaks
One at a time, at bdc2246, against the three comment suites (39 tests, all passing without a
break). Only the place of that message changed after it.

| break | tests that fail |
|---|---|
| counts as sent without a relay accepting it | 2 |
| trying again signs a new comment | 1 |
| stopping the proof of work is ignored | 1 |
| a private draft from Android opens as public | 1 |
| text typed before Private was turned on stays on the phone | 1 |
| a saved comment forgets its recipe | 1 |
| the recipe's author isn't named in the tags | 2 |
| an article that isn't a recipe gets a comment too | 1 |
| another account sends the first account's comment | 1 |

## Simulator checks
The real app with the switch on, in a local copy that was never committed, with made-up
accounts and recipes. Every relay connection and web request was sent to a relay and site on
the Mac. The app's open connections were read twice a second or more throughout, and none
went anywhere else. Numbers are the spec's tests.

- 2, without the website: a comment is one kind 1111 event with the recipe's `A`, `K`, `P`,
  `a`, `k`, `p` and `e`. No kind 1 was sent. It shows at once, and only once.
- 3, without the website: a reply to someone's comment keeps the recipe's `A`, names the
  comment as its parent, and shows under it.
- 7: a comment on a recipe whose id contains colons goes to the right address.
- 9: with every relay refusing, the text stays and the message shows. Trying again sends the
  same event, and it shows once.

Pictures: `docs/screenshots/recipes/comment-*.png`. At the largest text size the Publish
label is taller than its button. The composer already did that.

## Not checked
In the running app: comments on zap.cooking or Android (2, 3), sending from the feed and
from a saved draft (4), other replies (5), and the author's notification (16). Unit tests
cover what 4 and 5 send. A real device, a real signer app and VoiceOver by hand weren't
checked either.

Comments are off (`FeatureFlags.recipeCommentsEnabled`). With the switch off, two fixes for
private replies still apply; the PR describes them.
