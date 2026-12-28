import Foundation
import Testing
@testable import wisp

/// Emails, NIP-05 handles and Lightning addresses are spelled the same way.
/// Only one whose domain answers as an LNURL-pay endpoint becomes a pill.
@MainActor
struct LightningAddressPillTests {

    private func addresses(_ content: String, payable: Set<String> = []) -> [String] {
        ContentParser.parse(content: content, tags: [], isPayableAddress: { payable.contains($0) }).compactMap {
            if case .lightningAddress(let address) = $0 { return address } else { return nil }
        }
    }

    // MARK: Parsing

    @Test func unconfirmedHandlesStayText() {
        for content in [
            "Your NIP-05 handle is:\n\nvokyk@wordswithzaps.top",
            "Email hello@example.com and we'll reply",
        ] {
            #expect(ContentParser.parse(content: content, tags: []) == [.text(content)])
        }
    }

    @Test func onlyTheConfirmedAddressIsLiftedOut() {
        let segments = ContentParser.parse(
            content: "mail a@example.com or tip b@getalby.com now",
            tags: [],
            isPayableAddress: { $0 == "b@getalby.com" }
        )
        #expect(segments == [
            .text("mail a@example.com or tip "),
            .lightningAddress("b@getalby.com"),
            .text(" now"),
        ])
    }

    @Test func theSentencesPeriodGoesWithTheAddress() {
        func parse(_ content: String) -> [ContentSegment] {
            ContentParser.parse(content: content, tags: [], isPayableAddress: { $0 == "b@getalby.com" })
        }
        let start: [ContentSegment] = [.text("Tips to "), .lightningAddress("b@getalby.com")]
        #expect(parse("Tips to b@getalby.com.") == start)
        #expect(parse("Tips to b@getalby.com. Thanks") == start + [.text(" Thanks")])
        #expect(parse("Tips to b@getalby.com...") == start + [.text("...")])
        // Not payable: the text is untouched.
        #expect(parse("Email a@example.com.") == [.text("Email a@example.com.")])
    }

    @Test func privateHostsAreNeverAskedAbout() {
        var asked: [String] = []
        _ = ContentParser.parse(
            content: "me@printer.local you@router.lan chef@zap.cooking https://example.com/x@example.org",
            tags: [],
            isPayableAddress: { asked.append($0); return false }
        )
        #expect(asked == ["chef@zap.cooking"])
    }

    // MARK: Reading the endpoint's answer

    @Test func payRequestIsPayable() {
        let body = Data(#"{"tag":"payRequest","callback":"https://a.com/cb","minSendable":1000,"maxSendable":100000,"metadata":"[]"}"#.utf8)
        #expect(LnurlResolver.payability(status: 200, body: body) == .payable)
    }

    @Test func otherAnswersAreNotPayable() {
        #expect(LnurlResolver.payability(status: 404, body: Data()) == .notPayable)
        #expect(LnurlResolver.payability(status: 200, body: Data("<html></html>".utf8)) == .notPayable)
        #expect(LnurlResolver.payability(status: 200, body: Data(#"{"status":"ERROR","reason":"no such user"}"#.utf8)) == .notPayable)
    }

    @Test func serverTroubleSaysNothing() {
        for status in [408, 429, 500, 503] {
            #expect(LnurlResolver.payability(status: status, body: Data()) == .unknown)
        }
    }

    // MARK: Remembering answers

    private actor Server {
        private(set) var asked: [String] = []
        private var verdicts: [LightningAddressDirectory.Verdict]
        init(_ verdicts: [LightningAddressDirectory.Verdict]) { self.verdicts = verdicts }
        func answer(_ address: String) async -> LightningAddressDirectory.Verdict {
            asked.append(address)
            let verdict = verdicts.count > 1 ? verdicts.removeFirst() : verdicts[0]
            try? await Task.sleep(for: .milliseconds(50))
            return verdict
        }
    }

    @Test func oneRequestPerAddress() async {
        let server = Server([.payable])
        let directory = LightningAddressDirectory(lookup: { await server.answer($0) })
        async let first = directory.verdict(for: "Chef@Zap.Cooking")
        async let second = directory.verdict(for: "chef@zap.cooking")
        #expect(await [first, second] == [.payable, .payable])
        #expect(await directory.verdict(for: "chef@zap.cooking") == .payable)
        #expect(await server.asked == ["chef@zap.cooking"])
    }

    @Test func aFailedLookupIsRetriedLater() async {
        let server = Server([.unknown, .payable])
        var clock = Date(timeIntervalSince1970: 1_000_000)
        let directory = LightningAddressDirectory(lookup: { await server.answer($0) }, now: { clock })
        #expect(await directory.verdict(for: "chef@zap.cooking") == .unknown)
        #expect(await directory.verdict(for: "chef@zap.cooking") == .unknown)
        clock += LightningAddressDirectory.Verdict.unknown.lifetime + 1
        #expect(directory.cached("chef@zap.cooking") == nil)
        #expect(await directory.verdict(for: "chef@zap.cooking") == .payable)
        #expect(await server.asked.count == 2)
    }
}
