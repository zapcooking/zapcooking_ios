import Foundation

nonisolated enum Bolt11 {
    /// No invoice or total can be for more than every bitcoin there will ever be.
    static let maxSats: Int64 = 2_100_000_000_000_000
    /// The largest expiry read, in seconds: the width of the timestamp field, about a thousand years.
    static let maxExpiry: Int64 = 34_359_738_367

    private static let bech32Charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")
    /// All of an invoice's prefix: `ln`, the network, then the amount if it names one.
    private static let prefixRegex = try! NSRegularExpression(pattern: #"\Aln(?:bcrt|bc|tbs|tb|sb)(?:([0-9]+)([munp]?))?\z"#)

    struct DecodedInvoice {
        /// The exact amount. Nil when the invoice names none.
        let amountMsats: Int64?
        var amountSats: Int64? { amountMsats.map { $0 / 1000 } }
        let paymentHash: String?
        let description: String?
        let expiry: Int64
        let timestamp: Int64

        var isExpired: Bool {
            let now = Int64(Date().timeIntervalSince1970)
            return now > timestamp + expiry
        }
    }

    static func decode(_ invoice: String) -> DecodedInvoice? {
        var lower = invoice.lowercased()
        if lower.hasPrefix("lightning:") { lower = String(lower.dropFirst("lightning:".count)) }
        guard let pos = lower.lastIndex(of: "1"), pos > lower.startIndex else { return nil }
        let hrp = String(lower[..<pos])
        let dataStr = String(lower[lower.index(after: pos)...])
        guard dataStr.count >= 7 + 104 else { return nil }

        var data5 = [Int]()
        data5.reserveCapacity(dataStr.count)
        for c in dataStr {
            guard let idx = bech32Charset.firstIndex(of: c) else { return nil }
            data5.append(idx)
        }

        let dataLen = data5.count - 6
        if dataLen < 7 + 104 { return nil }

        let amountMsats: Int64?
        switch parseHrpAmount(hrp) {
        case .none: amountMsats = nil
        case .msats(let msats): amountMsats = msats
        case .invalid: return nil
        }

        var timestamp: Int64 = 0
        for i in 0..<7 {
            timestamp = (timestamp << 5) | Int64(data5[i])
        }

        let sigStart = dataLen - 104
        var offset = 7
        var paymentHash: String?
        var description: String?
        var expiry: Int64 = 3600

        while offset < sigStart {
            if offset + 3 > sigStart { break }
            let tag = data5[offset]
            let dataLength = (data5[offset + 1] << 5) | data5[offset + 2]
            offset += 3
            if offset + dataLength > sigStart { break }

            switch tag {
            case 1:
                if dataLength == 52, let bytes = convert5to8(data5, offset: offset, length: dataLength) {
                    paymentHash = Hex.encode(Data(bytes))
                }
            case 13:
                if let bytes = convert5to8(data5, offset: offset, length: dataLength) {
                    description = String(bytes: bytes, encoding: .utf8)
                }
            case 6:
                var exp: Int64 = 0
                for i in 0..<dataLength {
                    exp = (exp << 5) | Int64(data5[offset + i])
                    if exp > maxExpiry { return nil }
                }
                expiry = exp
            default: break
            }
            offset += dataLength
        }

        return DecodedInvoice(
            amountMsats: amountMsats,
            paymentHash: paymentHash,
            description: description,
            expiry: expiry,
            timestamp: timestamp
        )
    }

    private enum HrpAmount { case none, msats(Int64), invalid }

    private static func parseHrpAmount(_ hrp: String) -> HrpAmount {
        let ns = hrp as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let m = prefixRegex.firstMatch(in: hrp, range: range) else { return .invalid }
        guard m.range(at: 1).location != NSNotFound else { return .none }
        let amountStr = ns.substring(with: m.range(at: 1))
        let mult = ns.substring(with: m.range(at: 2))
        guard let amount = Int64(amountStr) else { return .invalid }
        // Compared before multiplying, so the multiplication can't overflow.
        let maxMsats = maxSats * 1000
        func times(_ msatsPerUnit: Int64) -> HrpAmount {
            amount <= maxMsats / msatsPerUnit ? .msats(amount * msatsPerUnit) : .invalid
        }
        switch mult {
        case "m": return times(100_000_000)
        case "u": return times(100_000)
        case "n": return times(100)
        // Ten of these make a millisat, the smallest amount there is.
        case "p": return amount % 10 == 0 && amount / 10 <= maxMsats ? .msats(amount / 10) : .invalid
        default:  return times(100_000_000_000)
        }
    }

    private static func convert5to8(_ data: [Int], offset: Int, length: Int) -> [UInt8]? {
        var acc = 0
        var bits = 0
        var result = [UInt8]()
        for i in 0..<length {
            acc = (acc << 5) | data[offset + i]
            bits += 5
            while bits >= 8 {
                bits -= 8
                result.append(UInt8((acc >> bits) & 0xFF))
            }
        }
        return result
    }
}

/// The check before every payment the member asked for by amount: the invoice that came back
/// must be for exactly that amount.
nonisolated enum InvoiceAmountCheck {
    static let mismatchMessage = "The invoice amount didn't match. Nothing was paid."

    /// False also for an invoice that names no amount or can't be read.
    static func passes(_ invoice: String, askedMsats: Int64) -> Bool {
        // Invoices are plain ASCII, all in one case.
        guard askedMsats > 0, invoice.utf8.allSatisfy({ $0 < 128 }), Bech32.hasValidChecksum(invoice) else { return false }
        let text = invoice.lowercased().hasPrefix("lightning:") ? String(invoice.dropFirst("lightning:".count)) : invoice
        guard text == text.lowercased() || text == text.uppercased() else { return false }
        return Bolt11.decode(invoice)?.amountMsats == askedMsats
    }

    /// The message when the recipient doesn't take this amount, with the range they do take.
    static func rangeProblem(askedMsats: Int64, min: Int64, max: Int64) -> String? {
        guard askedMsats < min || askedMsats > max else { return nil }
        return "Amount out of range (\(min / 1000 + (min % 1000 > 0 ? 1 : 0))–\(max / 1000) sats)"
    }

    /// The same check for a payment the Spark SDK prepared. The recipient must also get the
    /// whole amount, with the fee on top.
    static func passes(preparedSats: UInt64, invoiceMsats: UInt64?, feeOnTop: Bool, askedSats: Int64) -> Bool {
        guard feeOnTop, askedSats > 0, askedSats <= Bolt11.maxSats else { return false }
        return preparedSats == UInt64(askedSats) && invoiceMsats == UInt64(askedSats) * 1000
    }
}

nonisolated extension Int64 {
    /// Adds an amount to a running total of sats. The total stops at `Bolt11.maxSats`
    /// instead of overflowing, because amounts in zap receipts come from other people.
    mutating func addSats(_ sats: Int64) {
        let (sum, overflow) = addingReportingOverflow(sats)
        self = overflow ? Bolt11.maxSats : Swift.min(sum, Bolt11.maxSats)
    }
}
