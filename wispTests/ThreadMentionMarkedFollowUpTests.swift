import Foundation
import Testing
@testable import wisp

/// Regression for a thread that rendered only its first message. The real
/// thread's root author posted a follow-up that references the root solely
/// with a `mention` marker; NIP-10 parsing ignores mention-marked `e` tags, so
/// the follow-up had no parent and no anchor and was dropped — and the 14
/// replies hanging under it were keyed to a parent that was never placed, so
/// the walk never reached them. Fixture is the real thread's structure
/// (ids, authors, tags); content is irrelevant to the tree and omitted.
@Suite(.serialized)
@MainActor
struct ThreadMentionMarkedFollowUpTests {
    private static let rootId = "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0"
    private static let rootAuthor = "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"

    /// (id, pubkey, created_at, tags JSON)
    private static let replies: [(String, String, Int, String)] = [
        ("cf77bf48d847f688d15e10af087c1a52c2118ec3beef91647211bac2b62574e6", "f9935f853b610ca2a069302229bf3da3fa2c418e72e5721401bf3466b2b3cca7", 1795838362, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["t", "crypto"], ["t", "ethereum"], ["t", "airdrop"], ["t", "nostr"], ["t", "bitcoin"]]"#),
        ("2ba0d084964dbcc1eb0730396056cb5200afedae41fc542e343a6a3ce3be4878", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411", 1795838397, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "wss://relay.damus.io/", "mention", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["q", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "wss://relay.damus.io/", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["client", "Halo"]]"#),
        ("aef97d203f578b00924956ac25430ab2b0f9344d5a0ca46baaf73864c30feaaf", "a42f025def95e462ffbb048492dc9a1682eb3c65b218d0c476e9bfef6897b015", 1795838427, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"]]"#),
        ("209f460c2deb1ade12e42a730ff6f3ef084fd1a3e29548ecea68b860c381ca05", "5e5fc1434c928bcdcba6f801859d5238341093291980fd36e33b7416393d5a2c", 1795838524, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "wss://relay.primal.net/", "root", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"]]"#),
        ("b2bdaa1a5f314fff171abc93ba3624e03d330a2ab18b98e3ac71c6ca0acc20a0", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74", 1795838708, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "wss://relay.damus.io/", "root", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["e", "2ba0d084964dbcc1eb0730396056cb5200afedae41fc542e343a6a3ce3be4878", "wss://relay.primal.net/", "reply", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"]]"#),
        ("beec51bcf8b247718b5ba3ea8d07b8d9ad0041d699b111761ce79d30f34f535f", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411", 1795841485, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74"], ["e", "b2bdaa1a5f314fff171abc93ba3624e03d330a2ab18b98e3ac71c6ca0acc20a0", "", "reply", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74"], ["p", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74", ""], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411", ""], ["client", "Halo"]]"#),
        ("0000016ef480cda28c8c996b546d1106206396d620a71d326d2459e17e762c37", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74", 1795843355, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["e", "beec51bcf8b247718b5ba3ea8d07b8d9ad0041d699b111761ce79d30f34f535f", "", "reply"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["client", "Sidecar"], ["nonce", "1841744", "20"]]"#),
        ("e1ea6db8454afb07b3f7e6113dc51bfd257d8351ea93a993fe822e2fd3c55180", "977f36e5309cef6896d1e5d8452e2e709d26a85b6b7fc53324e4bbe5d18c62d3", 1795848253, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"]]"#),
        ("93805a355bbfa4ce58719de9cec4fa2eb122209bf08f5c7137569b31244b045a", "f54b90c805a590dbe475354708b03390d77baa96190535b4b8a521a409b56086", 1795857159, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "wss://relay.primal.net/", "root", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["e", "b2bdaa1a5f314fff171abc93ba3624e03d330a2ab18b98e3ac71c6ca0acc20a0", "wss://relay.primal.net/", "", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74"], ["e", "beec51bcf8b247718b5ba3ea8d07b8d9ad0041d699b111761ce79d30f34f535f", "wss://relay.primal.net/", "reply", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["p", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74", "wss://relay.azzamo.net/"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411", "wss://relay.damus.io/"], ["client", "Amethyst"]]"#),
        ("97a7a53083f1f1dbebbb537f6feb49a128aa1883f56591826a54a7f6d6ba95c8", "cdbb9e44a92663610ffdfbedc003f9e5077dbc6470ca54ce973e06f683546e16", 1795860909, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["e", "0000016ef480cda28c8c996b546d1106206396d620a71d326d2459e17e762c37", "", "reply", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74"], ["p", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["client", "Nostrich"]]"#),
        ("4b44b60e989b9e7b792b7928884b1c402b5372698962c8f1ef8d93a278ed3149", "55a450c3ee08a05be16c9e5b0e3d5102aa0d42b54e0d10971979bb98e1898a33", 1795861707, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["e", "0000016ef480cda28c8c996b546d1106206396d620a71d326d2459e17e762c37", "", "reply", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74"], ["p", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["client", "Nostr Vault on Android"]]"#),
        ("00000f5d61be493d07bc11bde88dc3582bdd957a03e6fd79d9e3cd3af8a25715", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74", 1795873587, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["e", "4b44b60e989b9e7b792b7928884b1c402b5372698962c8f1ef8d93a278ed3149", "", "reply"], ["p", "55a450c3ee08a05be16c9e5b0e3d5102aa0d42b54e0d10971979bb98e1898a33"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["client", "Sidecar"], ["nonce", "587419", "20"]]"#),
        ("00000ace4db458f59e45342fb9c306671f6ae1d9c0cb2127b046ed6fc756257c", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74", 1795873741, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["e", "97a7a53083f1f1dbebbb537f6feb49a128aa1883f56591826a54a7f6d6ba95c8", "", "reply"], ["p", "cdbb9e44a92663610ffdfbedc003f9e5077dbc6470ca54ce973e06f683546e16"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["client", "Sidecar"], ["p", "9226eda126c62e52a876e837485bd57b0509867bb0c731ee213723c66a1bde0e"], ["nonce", "1454909", "20"]]"#),
        ("43110f41d48091fe9c3ead49b5542acef8c63255cc109f07b3b6c83b52cd9838", "55a450c3ee08a05be16c9e5b0e3d5102aa0d42b54e0d10971979bb98e1898a33", 1795874144, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["e", "00000f5d61be493d07bc11bde88dc3582bdd957a03e6fd79d9e3cd3af8a25715", "", "reply", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74"], ["p", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74"], ["p", "55a450c3ee08a05be16c9e5b0e3d5102aa0d42b54e0d10971979bb98e1898a33"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["client", "Nostr Vault on Android"]]"#),
        ("0000055b178ecf09c7dfef76e1ba38efe31ca9c61cdf27efbe9c56dd1ba851d4", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74", 1795874495, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["e", "43110f41d48091fe9c3ead49b5542acef8c63255cc109f07b3b6c83b52cd9838", "", "reply"], ["p", "55a450c3ee08a05be16c9e5b0e3d5102aa0d42b54e0d10971979bb98e1898a33"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["client", "Sidecar"], ["nonce", "3986258", "20"]]"#),
        ("e0ea2b294bc623e48a6bd0085a43ba4d0227883f5c317b3a31d37aa3ba75d1fb", "9226eda126c62e52a876e837485bd57b0509867bb0c731ee213723c66a1bde0e", 1795874621, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["e", "00000ace4db458f59e45342fb9c306671f6ae1d9c0cb2127b046ed6fc756257c", "", "reply"], ["p", "cdbb9e44a92663610ffdfbedc003f9e5077dbc6470ca54ce973e06f683546e16", "", "mention"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411", "", "mention"], ["p", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74", "", "mention"], ["client", "Primal iOS"]]"#),
        ("995b399ce2b103f287fe8ee2d4eccc1fe73683c66af1d196b8107d35d58f9163", "cdbb9e44a92663610ffdfbedc003f9e5077dbc6470ca54ce973e06f683546e16", 1795874685, #"[["e", "5bce93774d6c1462484a31d27416b475e55198424b1756077d6657bbe25baaa0", "", "root"], ["e", "e0ea2b294bc623e48a6bd0085a43ba4d0227883f5c317b3a31d37aa3ba75d1fb", "", "reply", "9226eda126c62e52a876e837485bd57b0509867bb0c731ee213723c66a1bde0e"], ["p", "9226eda126c62e52a876e837485bd57b0509867bb0c731ee213723c66a1bde0e"], ["p", "cdbb9e44a92663610ffdfbedc003f9e5077dbc6470ca54ce973e06f683546e16"], ["p", "1bc70a0148b3f316da33fe3c89f23e3e71ac4ff998027ec712b905cd24f6a411"], ["p", "ee6ea13ab9fe5c4a68eaf9b1a34fe014a66b40117c50ee2a614f4cda959b6e74"], ["client", "Nostrich"]]"#),
    ]

    private func events() -> [NostrEvent] {
        Self.replies.map { id, pubkey, createdAt, tagsJSON in
            let tags = try! JSONSerialization.jsonObject(with: Data(tagsJSON.utf8)) as! [[String]]
            return NostrEvent(id: id, pubkey: pubkey, kind: 1, createdAt: createdAt, tags: tags,
                              content: "reply", sig: String(repeating: "0", count: 128))
        }
    }

    @Test func everyHeldReplyRenders() async {
        let rootEvent = NostrEvent(id: Self.rootId, pubkey: Self.rootAuthor, kind: 1, createdAt: 1795838351,
                                   tags: [], content: "root", sig: String(repeating: "0", count: 128))
        let all = events()
        await EventStore.shared.persist([rootEvent] + all)

        let vm = ThreadViewModel(seedEventId: Self.rootId, authorHint: nil,
                                 keypair: Keypair(privkey: "", pubkey: String(repeating: "a", count: 64)))
        await vm.start()
        for _ in 0..<50 where vm.nestedReplies.count < all.count {
            try? await Task.sleep(for: .milliseconds(100))
        }
        let shown = Set(vm.nestedReplies.map(\.id))
        let missing = all.filter { !shown.contains($0.id) }.map { String($0.id.prefix(8)) }
        #expect(missing.isEmpty, "replies held but not rendered: \(missing)")
    }
}
