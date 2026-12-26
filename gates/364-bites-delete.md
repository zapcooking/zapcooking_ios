# GATE — feat/ios-bites-delete (PR #364)

**Code frozen at 1fd4901.** After it comes only this file, which is the HEAD commit. `main` was at
b2eb3d1, which the branch starts from.

| gate | 1fd4901 |
|---|---|
| Build | pass |
| Full `-only-testing:wispTests` | 3185 passed / 7 failed / 24 skipped / 3216 |
| `gate.sh --parse` | PASS, all 7 in `KNOWN_FAILURES` |
| Five parts undone one at a time: naming the copies, looking up a lost answer, the account check, needing a confirmation, hiding the deleted clip | the right test failed each time, 5 of 5 |
| Screens on the iPhone 17e simulator | 7 of 8 passed. The article step failed twice, below |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The screens ran in a
test-only build with a throwaway account and made-up relays. No request went to a real relay.

## Checked on the simulator
- One signed request names both addresses, all three posts of the video and both kinds, and goes
  to the five Bites relays. Try again sends the same request.
- Refused by the three main relays: "We couldn't confirm that your Bite was deleted", and the clip
  stays. The same when their answer and the request are lost.
- Taken by all, or taken without an answer and then found: "Bite deleted."
- Taken by some: "Some servers haven't confirmed", and the next clip shows.
- The sheet in light, dark and the largest text size. Everything can be reached by scrolling.
- Bites off: an ordinary post's Delete asks, sends and hides as before, and there are no Bites requests.

## The article step, Bites off
The article that was deleted is gone, also after a restart. The step still failed, because an older
version of the same article, saved by an earlier run, was on the profile. The ordinary Delete names
only the newest version. `main` builds that request in the same way, so this isn't new: #374.
The step wasn't run on `main`.

## Not checked
VoiceOver, real relays, or a real iPhone.
