import Foundation
import Testing
@testable import wisp

/// "Zap N sats instead" on a Lightning invoice card — parity with Sidecar
/// (commit 00c10cd6), Android and web. Only a payment the wallet explicitly
/// refused as already paid or expired earns the offer, an ambiguous failure
/// never does, and it needs an amount to match, a note to attach to, and
/// someone else to zap.
struct InvoiceZapInsteadTests {

    // MARK: - Classifying a failed payment

    @Test func walletRefusals_areAlreadyPaidOrExpired() {
        // The fixed sentences `NwcWallet` / `SparkWallet` already produce.
        #expect(InvoiceZapInstead.payRefusal(forError: .other("This invoice has already been paid.")) == .alreadyPaid)
        #expect(InvoiceZapInstead.payRefusal(forError: .other("This invoice has expired.")) == .expired)
        // Raw wallet and NIP-47 wording that reached the sheet unmapped.
        #expect(InvoiceZapInstead.payRefusal(forErrorText: "Invoice already paid or canceled.") == .alreadyPaid)
        #expect(InvoiceZapInstead.payRefusal(forErrorText: "ALREADY_PAID") == .alreadyPaid)
        #expect(InvoiceZapInstead.payRefusal(forErrorText: "INVOICE_ALREADY_PAID") == .alreadyPaid)
        #expect(InvoiceZapInstead.payRefusal(forErrorText: "Preimage request already exists") == .alreadyPaid)
        #expect(InvoiceZapInstead.payRefusal(forErrorText: "RecipientRejected") == .alreadyPaid)
        #expect(InvoiceZapInstead.payRefusal(forErrorText: "IncorrectPaymentDetails") == .alreadyPaid)
        #expect(InvoiceZapInstead.payRefusal(forErrorText: "FAILURE_REASON_INCORRECT_PAYMENT_DETAILS") == .alreadyPaid)
        #expect(InvoiceZapInstead.payRefusal(forError: .rpcError(
            code: "PAYMENT_FAILED", message: "incorrect_or_unknown_payment_details")) == .alreadyPaid)
    }

    @Test func ambiguousFailures_neverEarnTheOffer() {
        let texts = [
            "Insufficient balance to pay this invoice.",
            "Could not find a payment route. Try again in a moment.",
            "Payment failed — your sats were not sent",
            "Request timed out",
            "PaymentExpired",
            "Payment expired before reaching recipient",
            "Wallet not connected",
            "No route found.",
        ]
        for text in texts {
            #expect(InvoiceZapInstead.payRefusal(forErrorText: text) == nil, "\"\(text)\" must stay indeterminate")
        }
    }

    // MARK: - Whether the pill is offered

    @Test func offered_onlyWithAnAmount_aNoteAndSomeoneElse() {
        func offered(
            _ sats: Int64?,
            note: Bool = true,
            own: Bool = false,
            preview: Bool = false,
            unpayable: Bool = true,
            zapsOnPosts: Bool = true,
            watchOnly: Bool = false
        ) -> Bool {
            InvoiceZapInstead.isOffered(
                amountSats: sats, hasNoteContext: note, isOwnNote: own,
                isPreview: preview, isUnpayable: unpayable,
                zapsOnPosts: zapsOnPosts, isWatchOnly: watchOnly
            )
        }
        #expect(offered(48))
        #expect(offered(1))
        #expect(!offered(nil), "an amountless invoice has nothing to match")
        #expect(!offered(0))
        #expect(!offered(48, note: false), "no note to attach the zap to")
        #expect(!offered(48, own: true), "never offer to zap yourself")
        #expect(!offered(48, preview: true), "the composer preview of an unsent note")
        #expect(!offered(48, unpayable: false), "a payable invoice keeps its Pay")
        #expect(!offered(48, zapsOnPosts: false), "post-level zap kill switch hides the pill")
        #expect(!offered(48, watchOnly: true), "watch-only accounts cannot sign zaps")
    }

    @Test func pillLabel_namesTheInvoiceAmount() {
        #expect(InvoiceZapInstead.pillLabel(amountSats: 69) == "Zap 69 sats instead")
        #expect(InvoiceZapInstead.pillLabel(amountSats: 1) == "Zap 1 sat instead")
    }

    @Test func largeZap_armsAtOrAboveTheZapSheetThreshold() {
        let threshold = ZapSheet.largeZapThresholdSats
        #expect(!InvoiceZapInstead.needsConfirm(amountSats: threshold - 1))
        #expect(InvoiceZapInstead.needsConfirm(amountSats: threshold))
        #expect(InvoiceZapInstead.needsConfirm(amountSats: threshold + 1))
    }

    @Test func maxZapLimit_matchesZapSheet() {
        let limit = ZapSheet.maxZapSats
        #expect(!InvoiceZapInstead.exceedsMaxZap(amountSats: limit))
        #expect(InvoiceZapInstead.exceedsMaxZap(amountSats: limit + 1))
    }

    @Test func definitiveFailures_retireThePill() {
        #expect(InvoiceZapInstead.isDefinitive(.noLightningAddress))
        #expect(InvoiceZapInstead.isDefinitive(.nostrZapsNotSupported))
        #expect(InvoiceZapInstead.isDefinitive(.amountOutOfRange(minSats: 1, maxSats: 2)))
        #expect(!InvoiceZapInstead.isDefinitive(.profileNotLoaded))
        #expect(!InvoiceZapInstead.isDefinitive(.lnurlUnreachable))
        #expect(!InvoiceZapInstead.isDefinitive(.invoiceFetchFailed))
        #expect(!InvoiceZapInstead.isDefinitive(.noWallet))
        #expect(!InvoiceZapInstead.isDefinitive(.payFailed("Insufficient balance to pay this invoice.")))
    }

    // MARK: - The card's state

    @Test func aRefusal_showsTheWalletsReason_andAPaidCardHasNothingToDoInstead() {
        var state = LightningInvoiceCardState()

        state.payRefused(.alreadyPaid)
        #expect(state.refusal == .alreadyPaid)
        #expect(state.error == "This invoice has already been paid.")
        #expect(state.zapPillAvailable)

        state.paySucceeded()
        #expect(state.settlement == .paid)
        #expect(state.refusal == nil)
        #expect(state.error == nil)
        #expect(!state.zapPillAvailable)
    }

    @Test func smallZap_sendsOnTheFirstTap() {
        var state = LightningInvoiceCardState()
        state.payRefused(.expired)
        #expect(state.zapTapSends(needsConfirm: false))
        state.tapZapPill(needsConfirm: false)
        #expect(!state.zapArmed)
    }

    @Test func largeZap_armsOnTheFirstTap_andSendsOnTheNext() {
        var state = LightningInvoiceCardState()
        state.payRefused(.alreadyPaid)
        #expect(!state.zapTapSends(needsConfirm: true))
        state.tapZapPill(needsConfirm: true)
        #expect(state.zapArmed)

        #expect(state.zapTapSends(needsConfirm: true))
        state.tapZapPill(needsConfirm: true)
        #expect(state.zapArmed)
    }

    @Test func failedZap_keepsThePill_unlessNothingARetryWouldFix() {
        var state = LightningInvoiceCardState()
        state.payRefused(.alreadyPaid)
        state.tapZapPill(needsConfirm: true)

        state.zapFailed(message: "Couldn't find a payment route to the recipient.", definitive: false)
        #expect(state.error == "Couldn't find a payment route to the recipient.")
        #expect(state.zapPillAvailable)
        #expect(!state.zapArmed, "a zap that failed comes back disarmed")

        state.zapFailed(message: "This account doesn't have a lightning address.", definitive: true)
        #expect(state.error == "This account doesn't have a lightning address.")
        #expect(!state.zapPillAvailable)
        #expect(!state.zapTapSends(needsConfirm: false))

        state.payRefused(.alreadyPaid)
        #expect(state.zapPillAvailable, "a fresh refusal puts the pill back")
    }

    @Test func zappedCard_isSettled() {
        var state = LightningInvoiceCardState()
        state.payRefused(.expired)
        state.tapZapPill(needsConfirm: false)
        state.zapSucceeded()
        #expect(state.settlement == .zapped)
        #expect(state.refusal == nil)
        #expect(state.error == nil)
        #expect(!state.zapPillAvailable)
    }

    // MARK: - The harness fixture

    @Test func harnessInvoice_decodesAs48SatsThatExpired() {
        let decoded = Bolt11.decode(InvoiceCardHarness.expiredInvoice)
        #expect(decoded?.amountSats == 48)
        #expect(decoded?.isExpired == true)
        #expect(decoded?.description == "For lunch")
        #expect(Bolt11.decode(InvoiceCardHarness.expiredLargeInvoice)?.amountSats == 10_001)
    }
}
