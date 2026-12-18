#if DEBUG
import SwiftUI

/// `-InvoiceCardHarness <scenario>`: the Lightning invoice card in each state
/// its "Zap N sats instead" pill appears in — the screenshot path for the
/// feature. It draws `LightningInvoiceCardBody`, the same drawing
/// `LightningInvoiceView` hosts in note content, so no login or wallet is
/// needed. `hosted` mounts the real `LightningInvoiceView`, for driving the
/// pill: with no wallet configured, a tap asks for one.
struct InvoiceCardHarness: View {
    enum Scenario: String {
        /// Off the clock: the pill is there from the start.
        case expired
        /// The wallet said the invoice was already paid when Pay was tapped.
        case alreadyPaid
        /// Large enough to need its confirm: outlined until it is armed.
        case large
        /// A large zap after its first tap.
        case largeArmed
        case paid
        case zapped
        case hosted
    }

    /// 48 sats, "For lunch", expired in November 2023. The 10,001-sat one is
    /// the same, one sat past the large-zap threshold.
    static let expiredInvoice = "lnbc480n1pj48ugqpp5qgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqdq0gehhygrvw4hxx6qxq9q9gcqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqwxhdq0"
    static let expiredLargeInvoice = "lnbc100010n1pj48ugqpp5qgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqyqszqgpqdq0gehhygrvw4hxx6qxq9q9gcqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqqq33udls"
    static let author = String(repeating: "c4", count: 32)
    static let eventId = String(repeating: "9d", count: 32)

    private static let summary = "For lunch"
    /// Reads "23h left".
    private static let hoursLeft: Int64 = 23 * 3600

    let scenario: Scenario

    var body: some View {
        ScrollView {
            VStack(spacing: 16) {
                switch scenario {
                case .expired:
                    card(sats: 48, secondsRemaining: 0, state: LightningInvoiceCardState())
                case .alreadyPaid:
                    card(sats: 48, secondsRemaining: Self.hoursLeft, state: Self.refused(.alreadyPaid))
                case .large:
                    card(sats: 10_000, secondsRemaining: 0, state: LightningInvoiceCardState())
                case .largeArmed:
                    card(sats: 10_000, secondsRemaining: 0, state: Self.armed)
                case .paid:
                    card(sats: 48, secondsRemaining: Self.hoursLeft, state: Self.settled(.paid))
                case .zapped:
                    card(sats: 48, secondsRemaining: 0, state: Self.settled(.zapped))
                case .hosted:
                    LightningInvoiceView(
                        invoice: Self.expiredInvoice,
                        amountSats: 48,
                        summary: Self.summary,
                        authorPubkey: Self.author,
                        eventId: Self.eventId
                    )
                }
            }
            .padding(16)
        }
        .background(Color.wispBackground.ignoresSafeArea())
    }

    private func card(sats: Int64, secondsRemaining: Int64, state: LightningInvoiceCardState) -> some View {
        LightningInvoiceCardBody(
            amountSats: sats,
            summary: Self.summary,
            secondsRemaining: secondsRemaining,
            isPreview: false,
            isExpired: secondsRemaining <= 0 || state.refusal == .expired,
            state: state,
            offersZapInstead: state.zapPillAvailable,
            isZapping: false,
            onCopy: {},
            onPay: {},
            onShowQR: {},
            onZapInstead: {}
        )
    }

    private static func refused(_ refusal: InvoiceZapInstead.PayRefusal) -> LightningInvoiceCardState {
        LightningInvoiceCardState().updated { $0.payRefused(refusal) }
    }

    private static var armed: LightningInvoiceCardState {
        refused(.alreadyPaid).updated { $0.tapZapPill(needsConfirm: true) }
    }

    private static func settled(_ settlement: LightningInvoiceCardState.Settlement) -> LightningInvoiceCardState {
        LightningInvoiceCardState().updated { state in
            if settlement == .paid { state.paySucceeded() } else { state.zapSucceeded() }
        }
    }
}
#endif
