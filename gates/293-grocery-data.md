# GATE — feat/ios-grocery-data (PR #293: grocery list data, no screens)

Branch cut from origin/main at 6fb9fcc. **Code frozen at 465457d.** This file is the
only commit after it and is the HEAD commit.

New files only, in `wisp/Grocery/`, `wispTests/Grocery/` and
`wispTests/Resources/grocery/`. Nothing in the app calls them yet, so there is no
screen to check by hand and no flag.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 465457d | 2471 passed / 4 failed / 24 skipped / 2499 |
| Failures outside `KNOWN_FAILURES` | none (`gate.sh --parse`: PASS) |
| Fixture sha256 against the spec and web `main` (56a2aadf) | all three match, in a test |
| `project.pbxproj` | no diff |

Xcode 27.2, iPhone 17 simulator, iOS 27.2,
`-parallel-testing-enabled NO -skipPackagePluginValidation`.

## Broken on purpose
Each of these made a test fail: writing recipe tags (F2), dropping an unreadable item
on an edit (F4) or when combining (C17), losing an item changed on one side and removed
on the other (C4, C6), keeping a tick for another amount (C8, C10) or unit (C12),
building on this phone's version (C17), using a week that isn't confirmed (G4), removing
a link that's still used (C16), ignoring our own earlier save (C19), keeping `sources`
after an edit (rule 5), ignoring the event's date, and comparing `é` the way Swift does.

## Compared with web's own code (one-off, not in the repo)
| what | cases | different |
|---|---|---|
| Ingredient parser, web `main` | 120,000 random lines and recipes | 0 |
| Combining, frontend #1106 at 3b34e8ec | 20,000 random edits | 0 |

The combining cases leave out what only web does: adding up recipe amounts, pantry
matches and stats. They also leave out a `recipeId` that changed by itself, which the
spec counts as a change and web doesn't.

## The branch's suites alone
```
-only-testing:wispTests/GroceryFixtureChecksumTests
-only-testing:wispTests/IngredientParserTests
-only-testing:wispTests/GroceryListTests
-only-testing:wispTests/GroceryGenerationTests
-only-testing:wispTests/GroceryCombineTests
```

## Not checked
A device, a real remote signer, opening an iOS-made list in web or Android, or
combining against Android's code.
