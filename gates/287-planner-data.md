# GATE — feat/ios-planner-data (PR #287: meal planner data, no screens)

Branch cut from origin/main at 9869ee9. **Code frozen at 8d9774b.** This file is
the only commit after it and is the HEAD commit.

New files only, in `wisp/MealPlan/`, `wispTests/MealPlan/` and
`wispTests/Resources/mealplan/`. Nothing in the app calls them yet, so there is
no screen to check by hand and no flag.

## Gates
| gate | result |
|---|---|
| Full serial `-only-testing:wispTests` at 8d9774b | 2409 passed / 5 failed / 24 skipped / 2438 |
| Failures in `KNOWN_FAILURES` | 4 of 5 |
| The fifth | `FreshRelayClientTests` "silence: the timeout restarts with every event", a timing test this branch doesn't touch. Its suite alone, 3 runs: 33/33 each |
| Fixture sha256 against web `docs/mealplan-contract.md` | both match, in a test |
| `project.pbxproj` | no diff |

Xcode 27.2 (27B52), iPhone 17 simulator, iOS 27.2,
`-parallel-testing-enabled NO -skipPackagePluginValidation`.

`gate.sh --parse` prints FAIL for this bundle, because the timing test isn't in
its known list.

## The branch's suites alone
```
-only-testing:wispTests/MealPlanWeekTests
-only-testing:wispTests/MealPlanSchemaTests
-only-testing:wispTests/MealPlanEventsTests
-only-testing:wispTests/MealPlanFixtureChecksumTests
-only-testing:wispTests/PlannerLogicTests
```

## Not checked
A device, a remote signer, or opening an iOS-made week in web or Android.
