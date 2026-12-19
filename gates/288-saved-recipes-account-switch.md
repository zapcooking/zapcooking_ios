# GATE — fix/saved-recipes-account-switch (PR #288, fixes #286)

Branch cut from origin/main at 9869ee9. **Code frozen at 7e387e6.** This file is
the only commit after it and is the HEAD commit.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 7e387e6 | 2372 passed / 4 failed / 24 skipped / 2400 |
| `gate.sh --parse` | PASS, all 4 failures in `KNOWN_FAILURES` |
| Repro at 7968d93, before the fix | fails as expected: B publishes A's recipe |
| Deliberate breaks | 7 of 8 caught |
| `project.pbxproj` | no diff |

The break that wasn't caught drops the owner check on lists in memory in
`knownList`. The signer check on the next line still blocks the wrong list.

Xcode 27.2 (27B52), iPhone 17 simulator, iOS 27.2,
`-parallel-testing-enabled NO -skipPackagePluginValidation`.

## The branch's suites alone
```
-only-testing:wispTests/RecipeBookmarkAccountSwitchTests
-only-testing:wispTests/RecipeBookmarkRepositoryTests
-only-testing:wispTests/RecipeCollectionManageTests
-only-testing:wispTests/RecipeSaveToggleTests
```

## Not checked
A device, a remote signer app, or live relays.
