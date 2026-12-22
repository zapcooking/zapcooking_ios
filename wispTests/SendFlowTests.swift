import Foundation
import Testing
@testable import wisp

/// The Send screen pays what its fields held when Pay was tapped. The wallet here is made up.
@MainActor
struct SendFlowTests {
    private let address = "cook@example.com"
    private let plain = SendPaymentPreview(feeSats: 1, willConvert: false)
    private let converting = SendPaymentPreview(feeSats: 3, willConvert: true)

    /// The screen's fields, and a wallet that writes down what it was asked for.
    @MainActor
    private final class Screen {
        let flow = SendFlow()
        var text = "cook@example.com"
        var type = WalletInputType.lightningAddressNeedsResolve("cook@example.com", info: nil)
        var sats: Int64? = 100

        var preview: Result<SendPaymentPreview?, WalletError> = .success(nil)
        var answer: Result<String, WalletError> = .success("paid")
        /// Happens while the preview, or the payment, is on its way.
        var duringPreview: () async -> Void = {}
        var duringPayment: () -> Void = {}

        private(set) var previewed: [SendRequest] = []
        private(set) var sent: [SendRequest] = []

        var request: SendRequest? { SendRequest(text: text, type: type, sats: sats) }
        var shown: SendPaymentPreview? { flow.preview(for: request) }

        func tapPay() async throws -> SendFlow.Outcome {
            _ = try #require(request)
            return await flow.pay(
                request!,
                prepare: { self.previewed.append($0); await self.duringPreview(); return self.preview },
                send: { self.sent.append($0); self.duringPayment(); return self.answer }
            )
        }
    }

    private func isPaid(_ outcome: SendFlow.Outcome) -> Bool { if case .paid = outcome { true } else { false } }
    private func asks(_ outcome: SendFlow.Outcome) -> Bool { if case .asks = outcome { true } else { false } }
    private func sentNothing(_ outcome: SendFlow.Outcome) -> Bool { if case .nothingSent = outcome { true } else { false } }

    @Test func anOrdinaryPayment_goesThroughOnce() async throws {
        for preview in [nil, plain] {
            let screen = Screen()
            screen.preview = .success(preview)
            #expect(isPaid(try await screen.tapPay()))
            #expect(screen.previewed == [.address(address, sats: 100)])
            #expect(screen.sent == [.address(address, sats: 100)])
            #expect(!screen.flow.isBusy)
        }
    }

    @Test func fieldsChangedDuringThePreview_dontChangeThePayment() async throws {
        let amount = Screen()
        amount.duringPreview = { amount.sats = 1_000 }
        #expect(isPaid(try await amount.tapPay()))
        #expect(amount.sent == [.address(address, sats: 100)])

        let text = Screen()
        (text.text, text.type) = ("lnbc1first", .bolt11(amountSats: 5))
        text.duringPreview = { text.text = "lnbc1second" }
        #expect(isPaid(try await text.tapPay()))
        #expect(text.sent == [.invoice("lnbc1first")])
    }

    @Test func agreeingToAPreview_paysWithoutAnother() async throws {
        let screen = Screen()
        screen.preview = .success(converting)
        #expect(asks(try await screen.tapPay()))
        #expect(screen.sent.isEmpty)
        #expect(screen.shown == converting)

        #expect(isPaid(try await screen.tapPay()))
        #expect(screen.previewed.count == 1)
        #expect(screen.sent == [.address(address, sats: 100)])
        #expect(screen.shown == nil)
    }

    @Test func anotherAmount_needsANewPreview() async throws {
        let screen = Screen()
        screen.preview = .success(converting)
        #expect(asks(try await screen.tapPay()))

        screen.sats = 1_000
        #expect(screen.shown == nil)
        #expect(asks(try await screen.tapPay()))
        #expect(screen.previewed == [.address(address, sats: 100), .address(address, sats: 1_000)])
        #expect(screen.sent.isEmpty)
    }

    @Test func aPreviewForAnEarlierText_isDropped() async throws {
        let screen = Screen()
        screen.preview = .success(converting)
        screen.duringPreview = { screen.text = "baker@example.com" }
        #expect(asks(try await screen.tapPay()))
        #expect(screen.shown == nil)
        #expect(screen.sent.isEmpty)
    }

    @Test func aFailedPreview_paysNothing() async throws {
        let screen = Screen()
        screen.preview = .failure(.invoiceAmountMismatch)
        guard case .failed(.invoiceAmountMismatch) = try await screen.tapPay() else { Issue.record("went on"); return }
        #expect(screen.sent.isEmpty)
        #expect(!screen.flow.isBusy)
    }

    @Test func closingDuringThePreview_paysNothing() async throws {
        for preview in [nil, plain, converting] {
            let screen = Screen()
            screen.preview = .success(preview)
            screen.duringPreview = { screen.flow.close() }
            #expect(sentNothing(try await screen.tapPay()))
            #expect(screen.sent.isEmpty)
            #expect(screen.shown == nil)

            screen.duringPreview = {}
            #expect(sentNothing(try await screen.tapPay()), "the screen is closed")
            screen.flow.open()
            _ = try await screen.tapPay()
            #expect(screen.previewed.count == 2, "it works again once it is back")
        }
    }

    @Test func closingAfterItWasSent_changesNothing() async throws {
        let screen = Screen()
        screen.duringPayment = { screen.flow.close() }
        #expect(isPaid(try await screen.tapPay()))
        #expect(screen.sent.count == 1)
    }

    @Test func aSecondTapDuringAPayment_doesNothing() async throws {
        let screen = Screen()
        var second: SendFlow.Outcome?
        screen.duringPreview = {
            screen.duringPreview = {}
            #expect(screen.flow.isBusy)
            second = try? await screen.tapPay()
        }
        #expect(isPaid(try await screen.tapPay()))
        #expect(sentNothing(try #require(second)))
        #expect(screen.sent.count == 1)
    }

    @Test func theFieldsAreARequest_onlyWhenComplete() {
        #expect(SendRequest(text: "lnbc1x", type: .bolt11(amountSats: 5), sats: 9) == .invoice("lnbc1x"))
        #expect(SendRequest(text: address, type: .lightningAddressNeedsResolve(address, info: nil), sats: 9) == .address(address, sats: 9))
        #expect(SendRequest(text: address, type: .lightningAddressNeedsResolve(address, info: nil), sats: nil) == nil)
        #expect(SendRequest(text: address, type: .unknown, sats: 9) == nil)
    }
}
