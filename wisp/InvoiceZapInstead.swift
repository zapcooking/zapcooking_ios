import Foundation

/// The "Zap N sats instead" offer on a Lightning invoice card, matching
/// Sidecar (commit 00c10cd6). An invoice that can no longer be paid — it was
/// already paid, or it expired — can still send the same amount to the author
/// of the note that carried it, as a zap on that note. The rules live here,
/// away from the views, so they can be tested.
nonisolated enum InvoiceZapInstead {
    /// Why the wallet refused to pay, when it refused for a reason a zap can
    /// stand in for.
    enum PayRefusal: Equatable {
        case alreadyPaid
        case expired

        /// What the card says about it — the wallets' own wording.
        var message: String {
            switch self {
            case .alreadyPaid: "This invoice has already been paid."
            case .expired: "This invoice has expired."
            }
        }
    }

    /// A payment failure that means the invoice can't be paid, or nil for
    /// anything ambiguous. Only the wallet's explicit "already paid" or
    /// "expired" counts: an indeterminate failure — no route, a timeout, a
    /// missing balance — never earns an offer to spend again.
    static func payRefusal(forError error: WalletError) -> PayRefusal? {
        payRefusal(forErrorText: error.localizedDescription)
    }

    static func payRefusal(forErrorText text: String) -> PayRefusal? {
        let lower = text.lowercased()
        if alreadyPaidTerms.contains(where: lower.contains) { return .alreadyPaid }
        if lower.contains("expired"),
           !lower.contains("paymentexpired"),
           !lower.contains("payment expired") {
            return .expired
        }
        return nil
    }

    /// The terms the wallet layers and NIP-47 services use, beside the fixed
    /// sentences `NwcWallet.friendlyPayError` and `SparkWallet.friendlyPayError`
    /// already produce ("This invoice has already been paid.").
    private static let alreadyPaidTerms = [
        "already been paid", "already paid", "already_paid", "alreadyexists",
        "preimage request already exists", "paid or canceled", "paid or cancelled",
        "invoice paid", "already settled", "recipientrejected", "incorrectpaymentdetails",
        "incorrect_or_unknown_payment_details", "failure_reason_incorrect_payment_details",
    ]

    /// Whether the card may offer the zap: there is an amount to match and a
    /// note to attach it to, the invoice can't be paid, post-level zaps are
    /// enabled (`ZapGate.postZapVisible()`), the viewer can sign (not
    /// watch-only), and it is not the viewer's own note or their unsent draft.
    static func isOffered(
        amountSats: Int64?,
        hasNoteContext: Bool,
        isOwnNote: Bool,
        isPreview: Bool,
        isUnpayable: Bool,
        zapsOnPosts: Bool = true,
        isWatchOnly: Bool = false
    ) -> Bool {
        guard let amountSats, amountSats >= 1 else { return false }
        return isUnpayable && hasNoteContext && !isOwnNote && !isPreview && zapsOnPosts && !isWatchOnly
    }

    static func pillLabel(amountSats: Int64) -> String {
        "Zap \(amountSats.formatted()) \(amountSats == 1 ? "sat" : "sats") instead"
    }

    /// Whether a zap at or above this amount arms first: the first tap only
    /// flips the pill to "Send zap". Reuses `ZapSheet`'s large-zap confirm
    /// threshold.
    static func needsConfirm(amountSats: Int64) -> Bool {
        amountSats >= ZapSheet.largeZapThresholdSats
    }

    /// Whether the invoice's amount exceeds the app's existing per-zap cap
    /// (`ZapSheet.maxZapSats`). Refused definitively on tap without touching
    /// the network or wallet.
    static func exceedsMaxZap(amountSats: Int64) -> Bool {
        amountSats > ZapSheet.maxZapSats
    }

    static var maxZapErrorMessage: String {
        "Max \(ZapSheet.maxZapSats.formatted()) sats per zap"
    }

    /// Whether a failed zap retires the pill: nothing a retry would fix, since
    /// the author can't take this zap at any amount. Anything else — the
    /// provider is down, the wallet found no route — leaves it in place.
    static func isDefinitive(_ failure: ZapSender.Failure) -> Bool {
        switch failure {
        case .noLightningAddress, .nostrZapsNotSupported, .amountOutOfRange: true
        case .profileNotLoaded, .lnurlUnreachable, .invoiceFetchFailed, .invoiceAmountMismatch, .noWallet, .payFailed: false
        }
    }
}

/// Where a Lightning invoice card stands beyond pay and expiry: the outcome of
/// a Pay attempt and of a "Zap instead" tap. Owned by `LightningInvoiceView`,
/// drawn by `LightningInvoiceCardBody`.
nonisolated struct LightningInvoiceCardState: Equatable {
    /// The card was paid or zapped here, and nothing more can happen to it.
    enum Settlement: Equatable {
        case paid
        case zapped
    }

    private(set) var settlement: Settlement?
    /// The wallet's reason for refusing a Pay attempt.
    private(set) var refusal: InvoiceZapInstead.PayRefusal?
    /// The card's inline error line.
    private(set) var error: String?
    /// A large zap is armed: the next tap on the pill sends it.
    private(set) var zapArmed = false
    /// A definitive zap failure took the pill away.
    private(set) var zapPillRetired = false

    /// Whether the pill is still on the table: nothing settled, and no
    /// definitive failure.
    var zapPillAvailable: Bool { settlement == nil && !zapPillRetired }

    mutating func payRefused(_ refusal: InvoiceZapInstead.PayRefusal) {
        guard settlement == nil else { return }
        self.refusal = refusal
        error = refusal.message
        // A fresh refusal puts the pill back even after a zap that could not
        // go out — the reader came back to this card wanting to send something.
        zapPillRetired = false
    }

    mutating func paySucceeded() {
        settlement = .paid
        refusal = nil
        error = nil
        zapArmed = false
    }

    /// Whether a tap on the pill sends the zap now. A large zap arms on its
    /// first tap — the pill turns to "Send zap" — and sends on the next.
    func zapTapSends(needsConfirm: Bool) -> Bool {
        zapPillAvailable && (!needsConfirm || zapArmed)
    }

    mutating func tapZapPill(needsConfirm: Bool) {
        guard zapPillAvailable else { return }
        error = nil
        if needsConfirm { zapArmed = true }
    }

    mutating func zapSucceeded() {
        settlement = .zapped
        refusal = nil
        error = nil
        zapArmed = false
    }

    mutating func zapFailed(message: String, definitive: Bool) {
        guard settlement == nil else { return }
        error = message
        zapArmed = false
        if definitive { zapPillRetired = true }
    }

    /// The changed copy, for a view whose `@State` this is: a callback that
    /// captured the view can't mutate the stored value in place, but it can
    /// assign a copy back.
    func updated(_ change: (inout LightningInvoiceCardState) -> Void) -> LightningInvoiceCardState {
        var copy = self
        change(&copy)
        return copy
    }
}
