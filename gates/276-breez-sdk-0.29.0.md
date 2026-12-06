# Gate 276: pin breez-sdk-spark-swift 0.29.0 (closes #263)

Branch `chore/breez-sdk-0.29.0`, cut from main at f63dace (after #275).
**Code frozen at 2766b1c.** This file is the only commit after it, and it is
the HEAD commit. A review fix breaks the freeze: push a fresh gate file last.

**Not device-tested.** The wallet has not been run on a phone against 0.29.0.
Seth runs send, receive and the Lightning address on his device before merge.

## What changed

- `wisp.xcodeproj/project.pbxproj`: the `exactVersion` pin, `0.28.1` → `0.29.0`.
  One line. Nothing else in the file.
- `Package.resolved`: `breez-sdk-spark-swift` `0.28.1` (ebcab2b) → `0.29.0`
  (74280a9, the upstream `0.29.0` tag). No other package moved. Resolved with
  `xcodebuild -resolvePackageDependencies`, not from the Xcode UI.
- `SparkWallet.swift:685`: `var tokenMetadata: TokenMetadata?` →
  `PaymentTokenMetadata?`. The build requires it (below). Approved by Seth
  before the edit.

`BreezConfig.sdkVersion` already said `0.29.0` (#252) and is not touched.
The untracked `wisp.xcodeproj/xcshareddata/` folder is not committed.

**pbxproj:** `git diff origin/main...HEAD -- wisp.xcodeproj/project.pbxproj`
is the pin line only.

## The source change, and #252

Since SDK 0.28.4 (upstream PR 1307), `PaymentDetails.token(metadata:…)`
carries a new `PaymentTokenMetadata` struct instead of `TokenMetadata`.
Against 0.29.0, main fails to compile:

```
SparkWallet.swift:687:37: error: cannot assign value of type
'PaymentTokenMetadata' to type 'TokenMetadata'
```

The payment-history mapping reads only `.ticker` and `.decimals` from the
value; both exist with the same types on the new struct. `TokenMetadata`
itself still exists (balances use it at lines 306–315) and is unchanged for
the app.

So #252 (8fd4828) could not have built against 0.29.0: line 685 was the
same there, and its pin was still 0.28.1. Its "builds clean" was a build
against 0.28.1.

## Toolchain and destination

Mac Studio, Xcode 27.2 (27B52),
`platform=iOS Simulator,id=90B23E20-BA47-4AD0-98EF-175513626A4B`
(iPhone 18 Pro, iOS 27.2), pre-booted with `ci_scripts/preboot-sim.sh`.
Same commands as `gates/237-schedule-api-client.md`.

**Stale module, evicted.** The first build after the resolve failed with
`file '…/breez_sdk_sparkFFI.h' has been modified since the module file
'…/breez_sdk_sparkFFI-….pcm' was built`. Both
`SwiftExplicitPrecompiledModules/breez_sdk_sparkFFI-*.pcm` files in the
`wisp-studio` DerivedData were deleted and the build re-run with the same
command. Any other machine that built 0.28.1 will need the same once.

## Results

| | passed | failed | skipped | total |
|---|---|---|---|---|
| #275's branch, a2c5c07 (main's tree at f63dace) | 2278 | 8 | 24 | 2310 |
| Branch, 2766b1c | 2279 | 7 | 24 | 2310 |
| Difference | +1 | −1 | 0 | 0 |

The first row is #275's gate run; main at f63dace is that tree plus its gate
file and was not run again.

The one test that moved is `BreezConfigTests/sdkVersionMatchesResolvedPackage`
(#263), which now passes. **The seven failures left are this machine's
baseline minus that test, and nothing else:**

- the known set: #4 `FeedRenderableTests/mentionTaggedNoteFollowsReplyGate`,
  #117 and #134 in `ColorHierarchyTests`;
- `BlockInstantHideTests/thread_swapsBlockedRepliesForThePlaceholder` (#238,
  #264);
- `SafetyTests/notificationDropsReplyInBlockedSubThread`,
  `SafetyTests/notificationIngestZapJudgedByResolvedActor`,
  `SafetyTests/purgeNonWotQualifiedScrubsInMemoryItems` (#57).

Four of those are outside `KNOWN_FAILURES`, so `gate.sh --parse` prints FAIL
for main and for this branch alike.

| gate | result |
|---|---|
| Build | TEST BUILD SUCCEEDED after the one-line change; no other compile error |
| Warnings | none on the changed line; the five in `SparkWallet.swift` (246, 332, 570, 715, 812) are on lines this branch does not touch. Not compared against a cold build of main |
| Full serial `wispTests` | 2279 / 7 / 24 / 2310 |
| `BreezConfigTests` | passes |
| pbxproj | pin line only |

The suite is hermetic: it does not open a Spark wallet or move sats. Nothing
here exercises the SDK at run time.

## Release notes, 0.28.2 → 0.29.0

From github.com/breez/spark-sdk releases. There are no separate notes for
0.28.3 or 0.28.5; those tags point at the same commits as 0.28.4 and 0.28.6.
The app does not use passkeys, bridging, cross-chain routes, HTLC claims or
token issuance.

| Area | Version | Change | Effect on the app |
|---|---|---|---|
| Send | 0.28.4 | New `fetchLightningSendStatus(invoice:)`: status and preimage of a Lightning payment | Additive; not called |
| Send / receive | 0.28.4 | Swaps use version 2 FROST adaptor signing when the signer supports it (PR 1309) | No API change for the default signer, but it is under the Lightning send and receive path. The thing to exercise on a device |
| Send | 0.29.0 | `ClaimHtlcPaymentRequest` gains optional `transferId`; new `fetchHtlcPayments` | Additive; not called |
| Receive | 0.28.6 | Failed or refunded cross-chain receives now appear in history as failed payments; unpaid Cash App purchases are no longer marked paid | `listPayments` can return failed rows it used to drop, only for flows the app does not start |
| Fees | 0.29.0 | Bridge only: with fees excluded the estimated fee is added in sats; on-chain Bitcoin bridge routes carry no partner fee | Not used |
| Fees | all | Nothing about Lightning, LNURL or deposit-claim fees | None |
| Lightning address | all | Nothing in the notes; `registerLightningAddress`, `checkLightningAddressAvailable`, `getLightningAddress`, `deleteLightningAddress` are unchanged in the Swift API diff | None |
| Passkeys | 0.29.0 | Registration and sign-in stop if secure random generation fails (PR 1346, hardening) | Not used |
| Other | 0.28.2 | The API key is sent when fetching the Orchestra (bridging) config | None |
| Other | 0.28.4 | `PaymentTokenMetadata` on token payments (PR 1307) | The compile error above |

## Device pass (Seth)

Spark wallet on a phone, this branch:

- wallet settings shows SDK 0.29.0, balance loads, history lists;
- receive a Lightning payment; send one (invoice and a zap);
- a USDB row in history still reads with its ticker and decimals (the
  changed line);
- Lightning address: current one shows; check / register / delete if wanted.
