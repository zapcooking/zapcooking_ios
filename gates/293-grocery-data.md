# GATE — feat/ios-grocery-data (PR #293: grocery list data, no screens)

Branch cut from origin/main at 6fb9fcc. **Code frozen at b9b6b4b.** This file's
update is the only commit after it and is the HEAD commit.

New files only, in `wisp/Grocery/`, `wispTests/Grocery/` and
`wispTests/Resources/grocery/`. Nothing in the app calls them yet, so there is no
screen to check by hand and no flag.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at b9b6b4b | 2472 passed / 4 failed / 24 skipped / 2500 |
| Failures outside `KNOWN_FAILURES` | none (`gate.sh --parse`: PASS) |
| Fixture sha256 against the spec and web `main` (56a2aadf) | all three match, in a test |
| `project.pbxproj` | no diff |

Xcode 27.2, iPhone 17 simulator, iOS 27.2,
`-parallel-testing-enabled NO -skipPackagePluginValidation`.

## Broken on purpose
Each of these made a test fail: writing recipe tags (F2), dropping an unreadable item
on an edit (F4) or when combining (C17), losing an item changed on one side and removed
on the other (C4, C6), keeping a tick for another amount (C8, C10), comparing `unit` (C6, C7, C12),
building on this phone's version (C17), using a week that isn't confirmed (G4), removing
a link that's still used (C16), ignoring our own earlier save (C19), keeping `sources`
after an edit (rule 5), ignoring the event's date, and comparing `é` the way Swift does.
All but the `unit` one were done at 465457d; b9b6b4b only takes `unit` out of the
comparison.

## Compared with web's own code (one-off, not in the repo)
| what | cases | different |
|---|---|---|
| Ingredient parser, web `main` | 120,000 random lines and recipes | 0 |
| Combining, frontend #1106 at 2e3ee48b | 40,000 random edits | 0 |

The combining cases leave out what only web does: adding up recipe amounts, pantry
matches and stats. They include a `recipeId` that changed by itself: 3,475 items changed
here and 2,497 there, of which 1,245 were removed on the other side and all stayed. Run
against #1106's earlier rules (3b34e8ec), the same cases gave 3,889 differences, so the
comparison does notice these rules.

## Known limit, the same in web
If both devices change an item to the same amount text, the cook's version wins and the
item is `manual`. If that result is then combined with a still newer version, the item can
go back to the other device's `unit`, `origin`, `normalizedName` and `sources`. The name,
amount and tick don't change, but the amount can follow its recipes again later on web.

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
