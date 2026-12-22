import Foundation
import Testing
@testable import wisp

/// Amounts and expiry times that no real invoice has are refused by the decoder, and totals of
/// zaps stop at a ceiling. All invoices and receipts are made up.
@MainActor
struct InvoiceLimitsTests {
    @Test func ordinaryInvoices_stillDecode() throws {
        for (amount, sats) in [("1m", 100_000), ("2500u", 250_000), ("210n", 21), ("210000p", 21), ("1", 100_000_000)] as [(String, Int64)] {
            #expect(Bolt11.decode(MadeUpInvoice.make(amount: amount))?.amountSats == sats, "\(amount)")
        }
        let open = try #require(Bolt11.decode(MadeUpInvoice.make(amount: "")))
        #expect(open.amountSats == nil)
        #expect(open.expiry == 3600)
        #expect(!open.isExpired)
        let day = try #require(Bolt11.decode(MadeUpInvoice.make(amount: "210n", expiryField: [2, 20, 12, 0])))
        #expect(day.expiry == 86_400)
    }

    @Test func amountsAboveEveryBitcoin_areRefused() {
        #expect(Bolt11.decode(MadeUpInvoice.make(amount: "21000000"))?.amountSats == Bolt11.maxSats)
        #expect(Bolt11.decode(MadeUpInvoice.make(amount: "21000000000m"))?.amountSats == Bolt11.maxSats)
        for amount in [
            "21000001", "21000000001m", "21000000000001u", "21000000000000010n",
            "92233720368", // more than every bitcoin, though it fits a 64-bit number
            "99999999999999", "9223372036854775807m", "9223372036854775807u", // too large once multiplied
            "9223372036854775807n", "99999999999999999999999", // too large to read
        ] {
            #expect(Bolt11.decode(MadeUpInvoice.make(amount: amount)) == nil, "\(amount)")
        }
    }

    @Test func expiryTimesOutOfRange_areRefused() throws {
        let largest = MadeUpInvoice.expiry(first: 7, rest: 31)
        let smallest = MadeUpInvoice.expiry(first: 8, rest: 0)
        let minusOne = MadeUpInvoice.expiry(first: 31, rest: 31)
        for field in [largest, smallest, minusOne, [1, 0, 0, 0, 0, 0, 0, 0]] {
            #expect(Bolt11.decode(MadeUpInvoice.make(amount: "210n", expiryField: field)) == nil, "\(field)")
        }
        // The longest one read still answers, also for the time left on its card.
        let longest = try #require(Bolt11.decode(MadeUpInvoice.make(amount: "210n", expiryField: Array(repeating: 31, count: 7))))
        #expect(longest.expiry == Bolt11.maxExpiry)
        #expect(!longest.isExpired)
        #expect(longest.timestamp + longest.expiry - Int64(Date().timeIntervalSince1970) > 0)
    }

    @Test func aNoteWithSuchAnInvoice_showsItAsText() {
        func hasCard(_ invoice: String) -> Bool {
            ContentParser.parse(content: "dinner \(invoice)", emojiMap: [:]).contains {
                if case .lightningInvoice = $0 { true } else { false }
            }
        }
        #expect(hasCard(MadeUpInvoice.make(amount: "210n")))
        #expect(!hasCard(MadeUpInvoice.make(amount: "99999999999999")))
        #expect(!hasCard(MadeUpInvoice.make(amount: "210n", expiryField: MadeUpInvoice.expiry(first: 7, rest: 31))))
        #expect(!hasCard(MadeUpInvoice.make(amount: "210n", expiryField: MadeUpInvoice.expiry(first: 8, rest: 0))))
    }

    @Test func aTotal_stopsAtTheCeiling() {
        var total: Int64 = 0
        total.addSats(21)
        total.addSats(1_000)
        #expect(total == 1_021)
        for _ in 0..<5_000 { total.addSats(Bolt11.maxSats) }
        #expect(total == Bolt11.maxSats)
        total.addSats(.max)
        #expect(total == Bolt11.maxSats)
    }

    @Test func largeReceipts_onAStreamAndOnOneNotificationRow_stopAtTheCeiling() {
        let stream = "30311:\(String(repeating: "a", count: 64)):\(UUID().uuidString)"
        let largest = MadeUpInvoice.make(amount: "21000000")
        for i in 0..<3 {
            LiveStreamRepository.shared.addArchivedZaps([
                NostrEvent(id: "\(stream)-\(i)", pubkey: "b", kind: 9735, createdAt: 1_000, tags: [["bolt11", largest]], content: "", sig: "")
            ], aTag: stream, announceFrom: 2_000)
        }
        #expect(LiveStreamRepository.shared.streamZapTotalsSats[stream] == Bolt11.maxSats)

        func zap(_ id: String) -> FlatNotificationItem {
            var item = FlatNotificationItem(id: id, kind: .zap, actorPubkey: "b", referencedEventId: "c", timestamp: 1_000)
            item.zapSats = Bolt11.maxSats
            return item
        }
        var row = zap("1")
        row.mergedZaps = (2..<5_000).map { zap("\($0)") }
        #expect(row.totalZapSats == Bolt11.maxSats)
    }
}
