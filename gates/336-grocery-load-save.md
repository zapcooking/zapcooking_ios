# GATE — feat/ios-grocery-load-save (PR #336)

`main` at d0e69c8 merged in. **Code frozen at 23ef50e.** This file is the HEAD commit and
the only change after it.

## Gates
| gate | result |
|---|---|
| Full `-only-testing:wispTests` at 23ef50e | 3042 passed / 7 failed / 24 skipped / 3073 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| Deliberate breaks | 28 of 28 caught (below) |
| `project.pbxproj` | no diff |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The suite ran in
two parts at the same time, on two simulators: 68 connection tests on iOS 27.2, the other
3005 on iOS 27.3.

The first full run, at 6bbfe01, had one failure more: L13. The grocery reader let a changed
copy of a list with a bad signature count as the real one, or the other way round. Fixed at
fb3d136, and the test now covers both orders.

## Deliberate breaks
One at a time, at fb3d136, against the four suites for combining, loading, saving and
deleting. The names are the spec's tests.

| spec | break | tests that fail |
|---|---|---|
| F2 | a recipe link goes in the visible tags | 1 |
| F4 | an unreadable item is dropped | 2 |
| L1 | no answer counts as no lists | 6 |
| L4 | only one page is read | 3 |
| L8 | an older version shows for a locked list | 1 |
| L9 | loading starts a save | 34 |
| L13 | an event's id isn't compared with what it says | 1 |
| L16 | a deletion isn't remembered | 10 |
| C4 | removed there wins over a change here | 1 |
| C6 | a changed recipe isn't a change | 2 |
| C8, C10 | a tick counts for any amount | 1 |
| C17 | the result is built on this phone's version | 7 |
| C21, C27 | saves sent from here are ignored as a base | 4 |
| C25 | an old save's items look added in every later one | 4 |
| C22, C26 | the base is always the confirmed version | 1 |
| S1 | a newer version isn't combined | 11 |
| S3 | saved without a complete check | 2 |
| S7 | a list deleted elsewhere is saved | 4 |
| S9 | a save without an answer is forgotten | 2 |
| S20 | Remove it publishes a deletion | 1 |
| S21 | no second check after signing | 2 |
| S24 | checked again after a relay accepted | 1 |
| D3 | a newer version is deleted too | 3 |
| D7 | a version loaded after the cook confirmed is deleted * | 1 |
| D8 | no second check after signing a deletion | 1 |
| A3 | goes on after the account is signed out * | 2 |
| A2 | a save signed by another account is sent * | 1 |
| A2 | a deletion signed by another account is sent * | 1 |

Those marked * weren't caught at first. Four tests were added for them at 23ef50e, and they
ran again there. No app code changed after fb3d136.

## Not checked
The running app: there's no screen yet. Real relays, a real signer app, a real device, and
lists saved by the website or Android.

Grocery lists are off (`FeatureFlags.groceryListsEnabled`). Unsaved changes are only in
memory until the fifth grocery PR, so the switch stays off until then.

## After the frozen code
One fix from review, in `GroceryStore.keepDeleted`: Keep this list was stuck when the deleted
version was a locked one. The new test is `keepDeletedAfterLocked`. Its steps were run on the
real store and reader code outside Xcode: they fail without the fix and pass with it. The test
itself hasn't been built in Xcode, and the full suite hasn't run since. Both come with the next
merge of `main`.

## After the merge with the work after 2.16
Three points from review, each with tests:
- **One list, before a save or a delete:** when no list is found and a relay sent something that
  isn't genuine, the list counts as not checked. Nothing is saved or deleted.
- **All lists:** a relay that sends 50 events that aren't genuine, or that nobody asked for, has
  failed, as in `RelayReader`. So the tab can't say there are no lists because of it.
- **After the signer refuses a save,** it's asked again only after Try again or another edit, or
  when the app starts again. A locked version found meanwhile doesn't change that, and neither
  does coming back to the app: the cook may be coming from the signer app. The notice says again
  that the signer refused once the locked version is gone.

| check | result |
|---|---|
| Loading, saving and deleting tests, run outside Xcode with stand-ins for signatures and encryption | 77 of 77 |
| Weakened copies, same way: 12 for these three points, 1 for `keepDeletedAfterLocked` | 13 of 13 caught |
| Type checks: app, module, tests | pass |

**Not run yet:** the Xcode build, the full suite, and these tests with real signatures. Still
switched off.
