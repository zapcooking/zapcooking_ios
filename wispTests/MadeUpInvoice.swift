import Foundation
@testable import wisp

/// Builds Lightning invoices for tests, with a checksum that is right and a signature that is not.
nonisolated enum MadeUpInvoice {
    private static let charset = Array("qpzry9x8gf2tvdw0s3jn54khce6mua7l")

    /// `amount` is the amount part as written in an invoice, such as `210n`. Empty for none.
    /// `expiryField` is thirteen 5-bit groups, the first of them first.
    static func make(
        amount: String, network: String = "lnbc", secondsAgo: Int = 60,
        expiryField: [Int]? = nil, hash: Character = "q"
    ) -> String {
        let hrp = network + amount
        let timestamp = Int(Date().timeIntervalSince1970) - secondsAgo
        var data = (0..<7).reversed().map { (timestamp >> ($0 * 5)) & 31 }
        data += [1, 1, 20] + Array(repeating: charset.firstIndex(of: hash)!, count: 52) // payment hash
        if let expiryField { data += [6, 0, expiryField.count] + expiryField }
        data += Array(repeating: 0, count: 104) // signature
        return hrp + "1" + String((data + checksum(hrp, data)).map { charset[$0] })
    }

    /// An expiry of thirteen groups: `first`, then twelve of `rest`.
    static func expiry(first: Int, rest: Int) -> [Int] { [first] + Array(repeating: rest, count: 12) }

    private static func checksum(_ hrp: String, _ data: [Int]) -> [Int] {
        let letters = hrp.unicodeScalars.map { Int($0.value) }
        let values = letters.map { $0 >> 5 } + [0] + letters.map { $0 & 31 } + data + Array(repeating: 0, count: 6)
        let generator = [0x3b6a57b2, 0x26508e6d, 0x1ea119fa, 0x3d4233dd, 0x2a1462b3]
        var check = 1
        for value in values {
            let top = check >> 25
            check = ((check & 0x1ffffff) << 5) ^ value
            for i in 0..<5 where (top >> i) & 1 == 1 { check ^= generator[i] }
        }
        check ^= 1
        return (0..<6).map { (check >> (5 * (5 - $0))) & 31 }
    }
}
