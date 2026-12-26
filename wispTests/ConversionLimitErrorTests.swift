import BreezSdkSpark
import Testing
@testable import wisp

/// Paying from the USD balance converts it to Bitcoin first. When the amount is outside what the
/// conversion accepts, the person sees a sentence, not a dump of the SDK's error.
@MainActor
struct ConversionLimitErrorTests {
    private func shown(tooSmall: Bool) -> String? {
        SparkWallet.lnurlPayError(SdkError.ConversionAmountOutOfRange(
            reason: "balance 5 is under 1000000", tooSmall: tooSmall, boundAmount: nil, docsUrl: "https://example.com"
        )).errorDescription
    }

    @Test func belowTheMinimum() {
        #expect(shown(tooSmall: true) == "The amount to convert from your USD balance is below the minimum.")
    }

    @Test func aboveTheMaximum() {
        #expect(shown(tooSmall: false)
            == "The amount to convert from your USD balance is above the maximum. Try a smaller payment.")
    }

    /// A zap runs the wallet's message through its own rewording, which must leave these alone.
    @Test func aZap_showsTheSameText() throws {
        for tooSmall in [true, false] {
            let text = try #require(shown(tooSmall: tooSmall))
            #expect(ZapAnimationStore.friendlyMessage(for: text) == text)
        }
    }
}
