import Foundation
import Testing
@testable import wisp

/// The app pays an invoice only when it is for exactly the amount asked for. Every invoice,
/// server and wallet here is made up, and nothing reaches the network.
@MainActor
@Suite(.serialized)
struct InvoiceAmountTests {
    /// 21 sats, as asked for in these tests.
    private static let exact = MadeUpInvoice.make(amount: "210n", hash: "z")

    /// What a server may answer to a request for 21 sats, none of which may be paid.
    private static var refused: [(name: String, invoice: String)] {
        let other = MadeUpInvoice.make(amount: "210n")
        let lookAlike = MadeUpInvoice.make(amount: "210n", hash: "k").uppercased().replacingOccurrences(of: "K", with: "\u{212A}")
        var list: [(name: String, invoice: String)] = [
            ("larger", MadeUpInvoice.make(amount: "21m")),
            ("a sat less", MadeUpInvoice.make(amount: "200n")),
            ("a millisat more", MadeUpInvoice.make(amount: "210010p")),
            ("half a sat more", MadeUpInvoice.make(amount: "215n")),
            ("a millisat less", MadeUpInvoice.make(amount: "209990p")),
            ("not a whole millisat", MadeUpInvoice.make(amount: "210001p")),
            ("no amount", MadeUpInvoice.make(amount: "")),
            ("empty", ""),
            ("plain text", "not an invoice"),
            ("an address", "cook@example.com"),
            ("an LNURL", "lnurl1dp68gurn8ghj7um9wfmxjcm99e3k7mf0v9cxj0m385ekvcenxc6r2c35xvukxefcv5mkvv34x5ekzd3ev56nyd3hxqurzepexejxxepnxscrvwfnv9nxzcn9xq6xyefhvgcxxcmyxymnserxfq5fns"),
            ("cut short", String(other.dropLast(3))),
            ("a letter changed", String(other.dropLast(20)) + "z" + String(other.suffix(19))),
            ("a letter that isn't used", String(other.dropLast(1)) + "b"),
            ("both cases", "LNBC" + String(exact.dropFirst(4))),
            ("a look-alike letter", lookAlike),
            ("other alphabets", "lnb🍲210n1" + String(other.suffix(170))),
        ]
        for prefix in prefixes {
            list.append((name: "prefix \(prefix.suffix(40))", invoice: MadeUpInvoice.make(amount: "", network: prefix)))
        }
        return list
    }

    /// Text that isn't an invoice's prefix, though it holds one. The checksum added to each is right.
    private static var prefixes: [String] {
        let larger = MadeUpInvoice.make(amount: "21m")
        return [
            "xxlnbc210n", " lnbc210n", "lnbc210n\n", "lnurl210n", "ln210n", "lnbc9x210n", "lnbc 210n", "lnbc210nn",
            "https://pay.example.com/?x=lnbc210n", "lightning:lightning:lnbc210n",
            "bitcoin:bc1qw508d6qejxtdg4y5r3zarvary0c5xw7kv8f3t4?amount=0.5&message=lnbc210n",
            larger + "?x=lnbc210n", larger + " lnbc210n",
        ]
    }

    // MARK: - The check itself

    @Test func anInvoiceForTheAmount_passes_inAnyUsualForm() {
        #expect(InvoiceAmountCheck.passes(Self.exact, askedMsats: 21_000))
        #expect(InvoiceAmountCheck.passes(Self.exact.uppercased(), askedMsats: 21_000))
        #expect(InvoiceAmountCheck.passes("lightning:" + Self.exact, askedMsats: 21_000))
        #expect(InvoiceAmountCheck.passes(MadeUpInvoice.make(amount: "210000p"), askedMsats: 21_000))
    }

    @Test func anyOtherInvoice_isRefused() {
        for (name, invoice) in Self.refused {
            #expect(!InvoiceAmountCheck.passes(invoice, askedMsats: 21_000), "\(name)")
        }
        #expect(!InvoiceAmountCheck.passes(MadeUpInvoice.make(amount: "0n"), askedMsats: 0))
        #expect(!InvoiceAmountCheck.passes(Self.exact, askedMsats: -21_000))
    }

    @Test func eachUnit_isReadExactly() {
        for (amount, msats) in [
            ("1m", 100_000_000), ("2500u", 250_000_000), ("210n", 21_000), ("210010p", 21_001), ("1", 100_000_000_000),
        ] as [(String, Int64)] {
            #expect(Bolt11.decode(MadeUpInvoice.make(amount: amount))?.amountMsats == msats, "\(amount)")
        }
        #expect(Bolt11.decode(MadeUpInvoice.make(amount: "210001p")) == nil)
    }

    @Test func aPaymentTheSparkSdkPrepared_followsTheSameRule() {
        func passes(_ sats: UInt64 = 21, _ msats: UInt64? = 21_000, onTop: Bool = true, asked: Int64 = 21) -> Bool {
            InvoiceAmountCheck.passes(preparedSats: sats, invoiceMsats: msats, feeOnTop: onTop, askedSats: asked)
        }
        #expect(passes())
        #expect(!passes(21, 2_100_000_000))
        #expect(!passes(21, 21_001))
        #expect(!passes(21, nil))
        #expect(!passes(22))
        #expect(!passes(onTop: false), "the fee must not come out of what the recipient gets")
        #expect(!passes(0, 0, asked: 0))
        #expect(!passes(asked: -21))
        #expect(!passes(asked: .max))
    }

    @Test func theSparkSdksOwnRefusals_showTheSameMessage() {
        struct Said: LocalizedError { let errorDescription: String? }
        func shown(_ text: String) -> String? {
            SparkWallet.lnurlPayError(Said(errorDescription: "SdkError.LnurlError(\"\(text)\")")).errorDescription
        }
        for text in [
            "Invoice amount is different than the user chosen amount", "Amount is bigger than the maximum allowed",
            "Amount is smaller than the minimum allowed", "invalid invoice",
        ] {
            #expect(shown(text) == InvoiceAmountCheck.mismatchMessage, "\(text)")
        }
        #expect(shown("insufficient funds") == "Insufficient balance to pay this invoice.")
        #expect(shown("the server is busy")?.contains("the server is busy") == true)
    }

    @Test func theRange_isShownInWholeSats() {
        func problem(_ msats: Int64) -> String? { InvoiceAmountCheck.rangeProblem(askedMsats: msats, min: 999_001, max: 5_000_999) }
        #expect(problem(999_000) == "Amount out of range (1000–5000 sats)")
        #expect(problem(5_001_000) == "Amount out of range (1000–5000 sats)")
        #expect(problem(999_001) == nil)
        #expect(problem(1_000_000) == nil)
        #expect(problem(5_000_999) == nil)
    }

    @Test func aFailedPreview_stopsThere() {
        let plain = SendPaymentPreview(feeSats: 1, willConvert: false)
        let converting = SendPaymentPreview(feeSats: 1, willConvert: true)
        guard case .stop(let error) = SendPreviewStep(.failure(.invoiceAmountMismatch)) else { Issue.record("went on"); return }
        #expect(error.errorDescription == InvoiceAmountCheck.mismatchMessage)
        guard case .stop = SendPreviewStep(.failure(.other("busy"))) else { Issue.record("went on"); return }
        guard case .confirm(converting) = SendPreviewStep(.success(converting)) else { Issue.record("not shown"); return }
        guard case .pay = SendPreviewStep(.success(plain)) else { Issue.record("stopped"); return }
        guard case .pay = SendPreviewStep(.success(nil)) else { Issue.record("stopped"); return }
    }

    // MARK: - Zaps

    @Test func aZap_paysTheExactInvoiceOnce() async throws {
        for sats in [1, 21, 1_000, 1_000_000] as [Int64] {
            let zap = try Zap(sats: sats, invoice: MadeUpInvoice.make(amount: "\(sats * 10)n"))
            defer { zap.close() }
            guard case .success = await zap.send() else { Issue.record("\(sats) sats was not sent"); continue }
            #expect(zap.wallet.paid == [zap.invoice])
        }
    }

    @Test func aZap_neverPaysAnotherInvoice() async throws {
        for (name, invoice) in Self.refused {
            let zap = try Zap(sats: 21, invoice: invoice)
            defer { zap.close() }
            guard case .failure(let failure) = await zap.send() else { Issue.record("sent: \(name)"); continue }
            #expect(failure.errorDescription == "The invoice amount didn't match. Nothing was paid.", "\(name)")
            #expect(zap.wallet.paid.isEmpty, "\(name)")
            #expect(LnurlStub.requests(host: zap.host).count == 2, "asked again: \(name)")
            #expect(EngagementRepository.shared.box(for: zap.eventId).counts.zapCount == 0, "\(name)")
            if let hash = Bolt11.decode(invoice)?.paymentHash {
                #expect(ZapSender.recipient(forPaymentHash: hash) != zap.recipient, "\(name)")
            }
        }
    }

    @Test func aZapFromAPost_showsTheReason_andIsNotKeptAsSent() async throws {
        let zap = try Zap(sats: 21, invoice: MadeUpInvoice.make(amount: "21m"))
        defer { zap.close() }
        let store = ZapAnimationStore.shared
        store.send(
            keypair: zap.me, wallet: zap.store, recipientPubkey: zap.recipient, recipientLud16: zap.address,
            eventId: zap.eventId, amountSats: 21
        )
        for _ in 0..<200 where store.errors[zap.eventId] == nil { try await Task.sleep(for: .milliseconds(25)) }
        #expect(store.errors[zap.eventId] == "The invoice amount didn't match. Nothing was paid.")
        #expect(!store.inFlight.contains(zap.eventId))
        #expect(!store.bursting.contains(zap.eventId))
        #expect(zap.wallet.paid.isEmpty)
    }

    @Test func aZapOfNothing_asksNobody() async throws {
        for sats in [0, -21, .max] as [Int64] {
            let zap = try Zap(sats: sats, invoice: Self.exact)
            defer { zap.close() }
            guard case .failure = await zap.send() else { Issue.record("\(sats) was sent"); continue }
            #expect(LnurlStub.requests(host: zap.host).isEmpty)
            #expect(zap.wallet.paid.isEmpty)
        }
    }

    /// Whatever the caller asked for.
    @Test func aZapOnAPrivateReply_isAlwaysPrivate() async throws {
        for isPrivateReply in [true, false] {
            let zap = try Zap(sats: 21, invoice: Self.exact)
            defer { zap.close() }
            try zap.knowSendersRelays()
            if isPrivateReply { PrivateInteractionStore.shared.markPrivate(zap.eventId, for: zap.me.pubkey) }
            guard case .success = await zap.send() else { Issue.record("not sent"); continue }
            let pay = try #require(LnurlStub.requests(host: zap.host).last)
            let request = try #require(URLComponents(url: pay, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "nostr" }?.value)
            #expect(request.contains(zap.me.pubkey) == !isPrivateReply)
            #expect(request.contains(#""anon""#) == isPrivateReply)
        }
    }

    /// The receipt of a private zap goes where the recipient reads. Someone who only writes to a
    /// relay doesn't look there.
    @Test(arguments: ["read", "write"])
    func aPrivateReceipt_isNotAskedForWhereTheRecipientOnlyWrites(marker: String) async throws {
        let zap = try Zap(sats: 21, invoice: Self.exact)
        defer { zap.close() }
        try zap.knowSendersRelays()
        try zap.knowRecipient(marker)
        PrivateInteractionStore.shared.markPrivate(zap.eventId, for: zap.me.pubkey)
        guard case .success = await zap.send() else { Issue.record("not sent"); return }
        let relays = try zap.receiptRelays()
        #expect(relays.contains("wss://relay.example.com"), "the sender's own")
        #expect(relays.contains("wss://recipient.example.com") == (marker == "read"))
    }

    // MARK: - Lightning addresses

    @Test func aLightningAddress_isPaidOnlyTheExactInvoice() async throws {
        let good = try Zap(sats: 21, invoice: Self.exact)
        defer { good.close() }
        guard case .success = await good.store.payLightningAddress(good.address, amountSats: 21) else {
            Issue.record("the exact invoice was refused"); return
        }
        #expect(good.wallet.paid == [Self.exact])

        for (name, invoice) in Self.refused {
            let bad = try Zap(sats: 21, invoice: invoice)
            defer { bad.close() }
            guard case .failure(let error) = await bad.store.payLightningAddress(bad.address, amountSats: 21) else {
                Issue.record("paid: \(name)"); continue
            }
            #expect(error.errorDescription == "The invoice amount didn't match. Nothing was paid.", "\(name)")
            #expect(bad.wallet.paid.isEmpty, "\(name)")
        }
    }

    @Test func anAmountTheServerDoesNotTake_isRefusedWithItsRange() async throws {
        for sats in [10, 5_001] as [Int64] {
            let zap = try Zap(sats: sats, invoice: MadeUpInvoice.make(amount: "10u"), min: 999_001, max: 5_000_000)
            defer { zap.close() }
            guard case .failure(let error) = await zap.store.payLightningAddress(zap.address, amountSats: sats) else {
                Issue.record("\(sats) was paid"); continue
            }
            #expect(error.errorDescription == "Amount out of range (1000–5000 sats)")
            #expect(LnurlStub.requests(host: zap.host).count == 1, "no invoice may be asked for")
            #expect(zap.wallet.paid.isEmpty)
        }
        let none = try Zap(sats: 0, invoice: Self.exact)
        defer { none.close() }
        guard case .failure = await none.store.payLightningAddress(none.address, amountSats: 0) else {
            Issue.record("nothing was paid for"); return
        }
        #expect(LnurlStub.requests(host: none.host).isEmpty)
    }
}

/// One member, one recipient and a Lightning server, all made up.
@MainActor
struct Zap {
    let me: Keypair
    fileprivate let wallet = RecordingWallet()
    let store: WalletStore
    let recipient: String
    private let recipientKey: Keypair
    let eventId = Hex.encode(Schnorr.randomPrivkey())
    let host = "\(UUID().uuidString.lowercased()).lnurl.test"
    let sats: Int64
    let invoice: String
    var address: String { "cook@\(host)" }

    init(sats: Int64, invoice: String, min: Int64 = 1_000, max: Int64 = 100_000_000_000) throws {
        func key() throws -> Keypair {
            let secret = Schnorr.randomPrivkey()
            return Keypair(privkey: Hex.encode(secret), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: secret)))
        }
        me = try key()
        let recipientKey = try key()
        self.recipientKey = recipientKey
        recipient = recipientKey.pubkey
        store = WalletStore(keypair: me, wallet: wallet)
        self.sats = sats
        self.invoice = invoice
        // Known already, so the zap doesn't look it up on a relay.
        #expect(RelayListRepository.shared.ingest(try Self.relays(of: recipientKey, 10002, "r")))
        LnurlStub.serve(host: host, invoice: invoice, min: min, max: max)
        _ = LnurlStub.isRegistered
    }

    /// A private zap looks up both sides' relays. So it doesn't do that on a real one.
    func knowSendersRelays() throws {
        #expect(RelayListRepository.shared.ingest(try Self.relays(of: me, 10002, "r")))
        saveOwnMessageRelays([])
        #expect(RelayListRepository.shared.ingestDm(try Self.relays(of: recipientKey, Nip51Lists.kindDmRelays, "relay")))
    }

    /// The sender's own. Just looked up, so it doesn't ask a real relay.
    func saveOwnMessageRelays(_ relays: [String]) {
        UserDefaults.standard.set(["relays": relays, "t": 1, "c": NostrClock.now()] as [String: Any], forKey: "peer_dm_relays_\(me.pubkey)")
    }

    /// The relays the receipt was asked for on.
    func receiptRelays() throws -> [String] {
        let pay = try #require(LnurlStub.requests(host: host).last)
        let text = try #require(URLComponents(url: pay, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "nostr" }?.value)
        let request = try #require(NostrEvent.fromJSON(text))
        return Array(try #require(request.tags.first { $0.first == "relays" }).dropFirst())
    }

    /// No message relays, and one ordinary relay. Both just looked up, so it doesn't ask a real one.
    func knowRecipient(_ marker: String) throws {
        let now = NostrClock.now(), url = "wss://recipient.example.com"
        UserDefaults.standard.set(["relays": [String](), "t": 0, "c": now] as [String: Any], forKey: "peer_dm_relays_\(recipient)")
        #expect(RelayListRepository.shared.ingest(try NostrEvent.sign(
            privkey32: Hex.decode(recipientKey.privkey) ?? Data(), pubkey: recipient, kind: 10002, createdAt: 2, tags: [["r", url, marker]], content: "")))
        var saved = UserDefaults.standard.dictionary(forKey: "relaylist_\(recipient)") ?? [:]
        saved["c"] = now
        UserDefaults.standard.set(saved, forKey: "relaylist_\(recipient)")
    }

    /// Signed: a list without a valid signature isn't kept.
    private static func relays(of account: Keypair, _ kind: Int, _ tag: String) throws -> NostrEvent {
        try NostrEvent.sign(privkey32: Hex.decode(account.privkey) ?? Data(), pubkey: account.pubkey, kind: kind,
                            createdAt: 1, tags: [[tag, "wss://relay.example.com"]], content: "")
    }

    func close() {
        for key in ["relaylist_", "peer_dm_relays_", "relay_settings_dm_"] { UserDefaults.standard.removeObject(forKey: key + me.pubkey) }
        UserDefaults.standard.removeObject(forKey: "peer_dm_relays_\(recipient)")
        UserDefaults.standard.removeObject(forKey: "relaylist_\(recipient)")
    }

    /// Not the active account, unless it's given: every test shares the active one's relay settings.
    func send(logins: RelayLogins? = nil) async -> Result<Void, ZapSender.Failure> {
        await ZapSender.sendZap(
            keypair: me, wallet: store, recipientPubkey: recipient, recipientLud16: address, eventId: eventId, amountSats: sats,
            logins: logins ?? RelayLogins(activeAccount: { nil })
        )
    }
}

/// A wallet that writes down what it was asked to pay.
@MainActor
private final class RecordingWallet: Wallet {
    private(set) var paid: [String] = []
    let balanceMsats: Int64? = nil
    let isConnected = true
    let statusLog = AsyncStream<String> { $0.finish() }
    let paymentReceived = AsyncStream<Int64> { $0.finish() }
    let balanceUpdates = AsyncStream<Int64> { $0.finish() }
    func hasConnection() -> Bool { true }
    func connect() async {}
    func disconnect() {}
    func fetchBalance() async -> Result<Int64, WalletError> { .failure(.notConnected) }
    func payInvoice(_ bolt11: String) async -> Result<String, WalletError> {
        paid.append(bolt11)
        return .success("paid")
    }
    func makeInvoice(amountMsats: Int64, description: String, expirySecs: Int64) async -> Result<String, WalletError> { .failure(.notConnected) }
    func listTransactions(limit: Int, offset: Int) async -> Result<[WalletTransaction], WalletError> { .success([]) }
}

/// The Lightning address servers: `/.well-known/lnurlp/…` answers with the limits, `/pay` with the invoice.
nonisolated private final class LnurlStub: URLProtocol, @unchecked Sendable {
    private struct Host { let invoice: String; let min: Int64; let max: Int64; var requests: [URL] = [] }
    private static let lock = NSLock()
    nonisolated(unsafe) private static var hosts: [String: Host] = [:]
    /// It stays: suites share it, and taking it out once does so for all of them.
    static let isRegistered = URLProtocol.registerClass(LnurlStub.self)

    static func serve(host: String, invoice: String, min: Int64, max: Int64) {
        lock.withLock { hosts[host] = Host(invoice: invoice, min: min, max: max) }
    }
    static func requests(host: String) -> [URL] { lock.withLock { hosts[host]?.requests ?? [] } }

    override class func canInit(with request: URLRequest) -> Bool { request.url?.host?.hasSuffix(".lnurl.test") == true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        guard let url = request.url, let name = url.host, let host = Self.lock.withLock({
            Self.hosts[name]?.requests.append(url)
            return Self.hosts[name]
        }) else { return }
        let answer: [String: Any] = url.path == "/pay" ? ["pr": host.invoice] : [
            "tag": "payRequest", "callback": "https://\(name)/pay", "allowsNostr": true,
            "minSendable": host.min, "maxSendable": host.max,
        ]
        client?.urlProtocol(self, didReceive: HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: answer))
        client?.urlProtocolDidFinishLoading(self)
    }
}
