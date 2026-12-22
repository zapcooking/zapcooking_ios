import Foundation
import Observation

/// One payment from the Send screen: what its fields held when Pay was tapped.
enum SendRequest: Equatable {
    case invoice(String)
    /// A Lightning address or LNURL, and the amount the member typed.
    case address(String, sats: Int64)

    /// Nil when the fields don't describe a payment yet.
    init?(text: String, type: WalletInputType, sats: Int64?) {
        switch type {
        case .bolt11:
            self = .invoice(text)
        case .sparkLnurl, .lightningAddressNeedsResolve:
            guard let sats else { return nil }
            self = .address(text, sats: sats)
        case .unknown:
            return nil
        }
    }

    var input: String {
        switch self {
        case .invoice(let text), .address(let text, _): text
        }
    }

    /// Nil for an invoice, which names its own amount.
    var sats: Int64? {
        if case .address(_, let sats) = self { return sats }
        return nil
    }
}

/// The steps of a payment on the Send screen: preview, a second tap if there is something to
/// agree to, then pay. Each step uses the request that was tapped, not what the fields hold later.
@MainActor
@Observable
final class SendFlow {
    enum Outcome {
        case paid
        case failed(WalletError)
        /// The preview needs the member's agreement first.
        case asks
        /// The screen was closed before the payment was sent, or a payment is already on its way.
        case nothingSent
    }

    private(set) var isBusy = false
    private(set) var isClosed = false
    private var previewed: (request: SendRequest, preview: SendPaymentPreview)?

    func open() { isClosed = false }

    /// Stops a payment that hasn't been sent yet. One on its way goes on.
    func close() { isClosed = true }

    /// The preview to agree to, only while the fields still hold what it was made for.
    func preview(for request: SendRequest?) -> SendPaymentPreview? {
        guard let previewed, previewed.request == request else { return nil }
        return previewed.preview
    }

    func pay(
        _ request: SendRequest,
        prepare: (SendRequest) async -> Result<SendPaymentPreview?, WalletError>,
        send: (SendRequest) async -> Result<String, WalletError>
    ) async -> Outcome {
        guard !isBusy, !isClosed else { return .nothingSent }
        isBusy = true
        defer { isBusy = false }

        let agreed = preview(for: request) != nil
        previewed = nil
        if !agreed {
            let step = SendPreviewStep(await prepare(request))
            guard !isClosed else { return .nothingSent }
            switch step {
            case .confirm(let preview):
                previewed = (request, preview)
                return .asks
            case .stop(let error):
                return .failed(error)
            case .pay:
                break
            }
        }
        switch await send(request) {
        case .success: return .paid
        case .failure(let error): return .failed(error)
        }
    }
}
