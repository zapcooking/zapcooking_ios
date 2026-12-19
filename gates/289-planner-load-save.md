# GATE — feat/ios-planner-load-save (PR #289)

Main at 6fb9fcc is merged in. **Code frozen at 3299a17.** This file is the only
commit after it and is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 8370e69 | 2485 passed / 4 failed / 24 skipped / 2513 |
| `PlannerSocketTests` at 3299a17, which only adds a line to one of its tests | 5 of 5 |
| `gate.sh --parse` | PASS, all 4 failures in `KNOWN_FAILURES` |
| Deliberate breaks | 25 of 25 caught, in two rounds |
| `project.pbxproj` | no diff |

Xcode 27.2 (27B52), iPhone 17 simulator, iOS 27.2,
`-parallel-testing-enabled NO -skipPackagePluginValidation`.

## Deliberate breaks, second round
For the two rules added after Chief's read: proof that a cook has no relay list, and
a relay that connects but never answers. One at a time at 8370e69, against
`PlannerSavingTests` and `PlannerSocketTests`.

| break |
|---|
| one indexer finishing proves there's no relay list |
| a relay that finishes twice counts as two |
| a failed relay list lookup is remembered |
| a silent relay never stops a save |
| an automatic retry or a new edit skips a silent relay |
| Try again skips a relay the cook wasn't told about |
| Try again never skips one |
| a skipped relay is forgotten after one save |
| Try again saves when too few relays answered |
| a version that was seen is forgotten when its relay goes silent |

"A failed lookup is remembered" wasn't caught at first: the test only looked again once
every relay answered. 3299a17 looks again while one is still silent, and catches it.

## Deliberate breaks, first round
At 437f5a8 and 050a44d, not repeated since. One at a time, against `PlannerLoadingTests` and `PlannerSavingTests`. The spec
requires L1, L4, S1, S4, S6, S11 and A2.

| spec | break |
|---|---|
| L1 | an unanswered week becomes empty |
| L4 | an unfinished read can be edited |
| L8 | the device copy counts as found on a relay |
| L9 | signatures aren't checked |
| L17 | a record is decrypted on every read |
| S1 | saves over the newer version |
| S4 | saves after an incomplete check; a quiet relay is ignored (two breaks) |
| S6 | ignores the date of the replaced record |
| S11 | drops edits made during a save |
| S17 | asks the signer again by itself |
| A2 | switching accounts drops the save |
| A3 | sign-out isn't checked |
| L16 | pantry isn't excluded |
| | "only if empty" replaces a meal |

Thirteen ran at 437f5a8. A3 wasn't caught there: the fake relay ignored a publish
from a cancelled save, which hid it. 050a44d counts attempts instead. A3, and L17
(whose first break didn't compile), then ran at 050a44d, which changes only tests.

## Not checked
A device, a remote signer app, live relays, or opening an iOS-made week on web or
Android.
