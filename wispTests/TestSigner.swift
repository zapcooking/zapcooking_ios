import Foundation
@testable import wisp

/// A made-up account that really signs, for code that checks signatures.
nonisolated struct TestSigner: Sendable {
    let privkey = Schnorr.randomPrivkey()
    let pubkey: String

    init() { pubkey = (try? Schnorr.xonlyPubkey(privkey32: privkey)).map(Hex.encode) ?? "" }

    /// Without `isSigned` it has a signature of the right length that isn't valid.
    func event(_ kind: Int = 1, tags: [[String]] = [], content: String = "", at: Int = 1_700_000_000, isSigned: Bool = true) -> NostrEvent {
        if isSigned, let event = try? NostrEvent.sign(privkey32: privkey, pubkey: pubkey, kind: kind, createdAt: at, tags: tags, content: content) {
            return event
        }
        return NostrEvent(id: NostrEvent.computeId(pubkey: pubkey, createdAt: at, kind: kind, tags: tags, content: content),
                          pubkey: pubkey, kind: kind, createdAt: at, tags: tags, content: content, sig: String(repeating: "c", count: 128))
    }
}
