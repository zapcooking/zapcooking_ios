# GATE — feat/member-badge (PR #356)

From `main` at b500ae7. **Code frozen at 8d3f7d1.** After it come only the pictures and this
file, which is the HEAD commit.

| gate | result |
|---|---|
| Build | pass the first time |
| Full `-only-testing:wispTests`, iPhone 17 | 3064 passed / 7 failed / 24 skipped / 3095 |
| `gate.sh --parse` | PASS, all 7 failures in `KNOWN_FAILURES` |
| `MemberBadgeScreenshotsUITests`, iPhone 17e and 18 Pro Max | 10 of 10 pass on each |
| `ProfileRecipesScreenshotsUITests`, iPhone 17e and 18 Pro Max | 4 of 4 pass on each |
| Deliberate breaks | 12 of 12 caught, run outside Xcode at ceb0f85; the files they change are the same now |
| `project.pbxproj` | no diff |

Xcode 27.3, `-parallel-testing-enabled NO -skipPackagePluginValidation`. The three runs went
side by side, one per simulator. The table is for 8d3f7d1.

## What this turn changed
The tests passed at ceb0f85, but the pictures showed two faults, fixed in 8d3f7d1:
- **Largest text sizes:** beside the name, the hat and "Follows you" left room for one letter
  per line on the iPhone 17e. They now go under the name. The new check fails on the old layout.
- **The "light" pictures were dark:** the test screen didn't use the app's own light and dark
  setting.

## Real lookups
Debug build on the iPhone 17e simulator, with a local edit (not in this PR) that opens the real
`ProfileView` for a given public key. The rest of the app code was that of 8d3f7d1. The simulator
reported a US App Store by itself.

| person | shown |
|---|---|
| an active member | orange hat |
| a Founder | gold hat |
| not a member | no hat |

Afterwards the app's whole data folder, `Cache.db-wal` included, was searched for the three keys
and for `api/membership`:
- **No trace of the badge lookup:** `api/membership` appears nowhere.
- **Control:** with the lookup put back on the old client, on another simulator, the same search
  found `api/membership` 9 times in `Cache.db-wal`.
- **The keys do appear elsewhere, from things a profile already did before this PR:** the app's
  database of notes, its saved profiles, and for the Founder the cached answer of the
  `nostr.json` name check.

## Not checked
A real device, a real change of App Store country, VoiceOver by ear, or an iPad. The screen test
for a changing country feeds the country by hand. The test screens ask public relays about
made-up people, as before.
