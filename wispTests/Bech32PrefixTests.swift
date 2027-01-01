import Foundation
import Testing
@testable import wisp

/// A bech32 prefix must be plain ASCII. All keys and values are made up.
struct Bech32PrefixTests {
    private static let good = Bech32.encode(hrp: "pzap", data: Data((0..<48).map { UInt8($0) }))

    @Test func aPrefix_mustBePlainASCII() throws {
        for character in ["\u{2000}", "\u{2019}", "\u{1F600}"] {
            #expect(Bech32.decode("pzap1" + character + "1qqqqqq") == nil)
        }
        let decoded = try #require(Bech32.decode(Self.good))
        #expect(decoded.hrp == "pzap")
        #expect(decoded.data == Data((0..<48).map { UInt8($0) }))
    }

    @Test func aPrivateZapsSender_isReadWithTheSameRule() throws {
        let pubkey = String(repeating: "ab", count: 32)
        let key = Data(repeating: 7, count: 32)
        for value in ["pzap1\u{2019}1qqqqqq_iv1qqqqqq", Self.good + "_iv1\u{2019}1qqqqqq"] {
            let description = try JSONSerialization.data(withJSONObject: [
                "pubkey": pubkey, "content": "", "tags": [["anon", value]],
            ] as [String: Any])
            let receipt = NostrEvent(
                id: "", pubkey: String(repeating: "cd", count: 32), kind: 9735, createdAt: 1_000,
                tags: [["description", String(decoding: description, as: UTF8.self)]], content: "", sig: ""
            )
            let sender = try #require(Nip57.resolveZapSender(receipt: receipt, recipientPrivkey32: key))
            #expect(sender.pubkey == pubkey)
            #expect(sender.message.isEmpty)
            #expect(sender.isPrivate)
        }
    }
}
