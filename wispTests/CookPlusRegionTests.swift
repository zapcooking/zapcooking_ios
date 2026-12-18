import Foundation
import Testing
@testable import wisp

/// The Cook+ region gate: US storefront only, failing closed. The
/// storefront is always injected (a country code, or the `watch` seam's
/// sources); nothing here reaches StoreKit, and the unit-test host never
/// starts `CookPlusRegion.shared`.
@MainActor
struct CookPlusRegionTests {

    // MARK: - Storefront mapping

    @Test func onlyUSAIsTheUS() {
        #expect(CookPlusRegion.isUS(countryCode: "USA"))
        for code: String? in [nil, "", "GBR", "CAN", "usa", "US", "USA "] {
            #expect(!CookPlusRegion.isUS(countryCode: code), "\(String(describing: code))")
        }
    }

    /// Fail closed: before any answer, the region is not US.
    @Test func unknownStorefrontIsNotUS() {
        #expect(!CookPlusRegion().isUSStorefront)
    }

    @Test func nilOrForeignAnswerStaysNotUS() async throws {
        for code: String? in [nil, "GBR"] {
            let region = CookPlusRegion()
            let (updates, continuation) = AsyncStream<String?>.makeStream()
            let task = region.watch(current: { code }, updates: updates)
            continuation.finish()
            await task.value
            #expect(!region.isUSStorefront)
        }
    }

    // MARK: - Every Cook+ feature, one matrix

    /// Each feature: visible on US ∧ flag; hidden on non-US ∧ flag, on an
    /// unknown storefront, and with the flag off. Membership is not an
    /// input to any gate, so a member outside the US is hidden too.
    @Test func featureMatrix() {
        let unknown = CookPlusRegion().isUSStorefront
        let note = "dinner https://example.com/dish.jpg"
        let features: [(name: String, visible: (_ flag: Bool, _ us: Bool) -> Bool)] = [
            ("cheffy", { CheffyGate.entryVisible(flagEnabled: $0, isUSStorefront: $1) }),
            ("noteReview", { NoteReviewTrigger.isEligible(noteContent: note, flagEnabled: $0, isUSStorefront: $1) }),
            ("altTextAi", { AltTextAiGate.visible(flagEnabled: $0, isUSStorefront: $1) }),
        ]
        for feature in features {
            #expect(feature.visible(true, true), "\(feature.name): US + flag")
            #expect(!feature.visible(true, false), "\(feature.name): non-US + flag")
            #expect(!feature.visible(true, unknown), "\(feature.name): unknown storefront")
            #expect(!feature.visible(false, true), "\(feature.name): flag off")
        }
        // The shipped flags are on; the region alone decides.
        #expect(FeatureFlags.cheffyEnabled && FeatureFlags.noteReviewEnabled && FeatureFlags.altTextAiEnabled)
    }

    // MARK: - The membership link

    @Test func link_onlyWithLinkoutFlagAndUSStorefront() {
        #expect(CookPlusMembershipLink.visible(linkoutEnabled: true, isUSStorefront: true))
        #expect(!CookPlusMembershipLink.visible(linkoutEnabled: true, isUSStorefront: false))
        #expect(!CookPlusMembershipLink.visible(linkoutEnabled: false, isUSStorefront: true))
        #expect(!CookPlusMembershipLink.visible(linkoutEnabled: false, isUSStorefront: false))
        #expect(!CookPlusMembershipLink.visible(linkoutEnabled: true, isUSStorefront: CookPlusRegion().isUSStorefront))
        // Shipped: the kill switch is on, so the region decides.
        #expect(FeatureFlags.membershipLinkoutEnabled)
    }

    /// The web membership page in the external browser, and no price in
    /// the button.
    @Test func link_targetAndCopy() {
        #expect(CookPlusMembershipLink.url.absoluteString == "https://zap.cooking/membership")
        #expect(CookPlusMembershipLink.title == "Get Cook+")
        #expect(!CookPlusMembershipLink.title.contains("$"))
        let hasDigit = CookPlusMembershipLink.title.contains { $0.isNumber }
        #expect(!hasDigit)
    }

    // MARK: - Mid-session answers

    /// A slow first answer counts as not-US while it's pending, and turns
    /// the features on when it arrives.
    @Test func lateUSAnswerTurnsFeaturesOn() async throws {
        let region = CookPlusRegion()
        let (answer, answerContinuation) = AsyncStream<String?>.makeStream()
        let (updates, updatesContinuation) = AsyncStream<String?>.makeStream()
        let task = region.watch(
            current: {
                var iterator = answer.makeAsyncIterator()
                return await iterator.next() ?? nil
            },
            updates: updates
        )
        try await Task.sleep(for: .milliseconds(50))
        #expect(!region.isUSStorefront)
        #expect(!CheffyGate.entryVisible(isUSStorefront: region.isUSStorefront))

        answerContinuation.yield("USA")
        try await waitUntil { region.isUSStorefront }
        #expect(CheffyGate.entryVisible(isUSStorefront: region.isUSStorefront))
        #expect(CookPlusMembershipLink.visible(isUSStorefront: region.isUSStorefront))

        updatesContinuation.finish()
        await task.value
    }

    /// `Storefront.updates` moving from the US to another storefront turns
    /// every Cook+ feature and the link off mid-session.
    @Test func updateFromUSToNonUSTurnsFeaturesOff() async throws {
        let region = CookPlusRegion()
        let (updates, continuation) = AsyncStream<String?>.makeStream()
        let task = region.watch(current: { "USA" }, updates: updates)
        try await waitUntil { region.isUSStorefront }

        let note = "dinner https://example.com/dish.jpg"
        #expect(CheffyGate.entryVisible(isUSStorefront: region.isUSStorefront))
        #expect(NoteReviewTrigger.isEligible(noteContent: note, isUSStorefront: region.isUSStorefront))
        #expect(AltTextAiGate.visible(isUSStorefront: region.isUSStorefront))
        #expect(CookPlusMembershipLink.visible(isUSStorefront: region.isUSStorefront))

        continuation.yield("GBR")
        continuation.finish()
        await task.value

        #expect(!region.isUSStorefront)
        #expect(!CheffyGate.entryVisible(isUSStorefront: region.isUSStorefront))
        #expect(!NoteReviewTrigger.isEligible(noteContent: note, isUSStorefront: region.isUSStorefront))
        #expect(!AltTextAiGate.visible(isUSStorefront: region.isUSStorefront))
        #expect(!CookPlusMembershipLink.visible(isUSStorefront: region.isUSStorefront))
    }

    // MARK: - Helpers

    private func waitUntil(
        timeout: Duration = .seconds(2),
        _ condition: @MainActor () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                Issue.record("condition not met within \(timeout)")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
