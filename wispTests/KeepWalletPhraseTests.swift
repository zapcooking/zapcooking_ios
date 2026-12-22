import Foundation
import Security
import Testing
@testable import wisp

/// Setting up a Spark wallet never loses a phrase that's already stored (#318). Every phrase is made up.
@MainActor
@Suite(.serialized)
struct KeepWalletPhraseTests {
    private let first = "made up phrase one"
    private let second = "made up phrase two"

    // MARK: - With the real keychain

    private func withAccount(_ body: (String) throws -> Void) rethrows {
        let pubkey = "test\(UUID().uuidString.lowercased())"
        defer {
            WalletKeychain.deleteSparkMnemonic(for: pubkey)
            WalletKeychain.deleteKeptSparkMnemonics(for: pubkey)
        }
        try body(pubkey)
    }

    @Test func anotherPhrase_keepsEveryEarlierOne() throws {
        try withAccount { pubkey in
            for phrase in [first, second, "made up phrase three"] {
                try WalletKeychain.saveSparkMnemonic(phrase, for: pubkey)
            }
            #expect(WalletKeychain.loadSparkMnemonic(for: pubkey) == "made up phrase three")
            #expect(Set(WalletKeychain.keptSparkMnemonics(for: pubkey)) == [first, second])
        }
    }

    @Test func samePhraseAgain_keepsNothing() throws {
        try withAccount { pubkey in
            try WalletKeychain.saveSparkMnemonic(first, for: pubkey)
            try WalletKeychain.saveSparkMnemonic("  Made up  PHRASE one ", for: pubkey)
            #expect(WalletKeychain.loadSparkMnemonic(for: pubkey) == first)
            #expect(WalletKeychain.keptSparkMnemonics(for: pubkey).isEmpty)
        }
    }

    /// A phrase in use again isn't also a kept one, or "Remove wallet" would leave a copy.
    @Test func goingBackToAKeptPhrase_movesIt() throws {
        try withAccount { pubkey in
            for phrase in [first, second, first] { try WalletKeychain.saveSparkMnemonic(phrase, for: pubkey) }
            #expect(WalletKeychain.loadSparkMnemonic(for: pubkey) == first)
            #expect(WalletKeychain.keptSparkMnemonics(for: pubkey) == [second])
        }
    }

    @Test func removingTheWallet_leavesKeptPhrases() throws {
        try withAccount { pubkey in
            try WalletKeychain.saveSparkMnemonic(first, for: pubkey)
            try WalletKeychain.saveSparkMnemonic(second, for: pubkey)
            WalletKeychain.deleteSparkMnemonic(for: pubkey)
            #expect(WalletKeychain.keptSparkMnemonics(for: pubkey) == [first])
        }
    }

    @Test func deletingAnAccount_removesItsKeptPhrasesOnly() throws {
        try withAccount { doomed in
            try withAccount { other in
                for pubkey in [doomed, other] {
                    try WalletKeychain.saveSparkMnemonic(first, for: pubkey)
                    try WalletKeychain.saveSparkMnemonic(second, for: pubkey)
                }
                AccountDeletion.clearKeychain(pubkey: doomed)
                #expect(WalletKeychain.loadSparkMnemonic(for: doomed) == nil)
                #expect(WalletKeychain.keptSparkMnemonics(for: doomed).isEmpty)
                #expect(WalletKeychain.keptSparkMnemonics(for: other) == [first])
            }
        }
    }

    /// "Use my default wallet" and sign-up.
    @Test func defaultWallet_keepsAStoredPhrase() throws {
        try withAccount { pubkey in
            try WalletKeychain.saveSparkMnemonic(first, for: pubkey)
            let phrase = try SparkWallet(pubkey: pubkey).generateDefaultFromPrivkey(Data(repeating: 7, count: 32))
            #expect(WalletKeychain.loadSparkMnemonic(for: pubkey) == phrase)
            #expect(WalletKeychain.keptSparkMnemonics(for: pubkey) == [first])
        }
    }

    // MARK: - When the keychain fails

    /// What the setup screen calls. The stored item here is one the app can't read.
    @Test func setup_whenTheOldPhraseCantBeRead_changesNothingAndSaysSo() async throws {
        let priv = Schnorr.randomPrivkey()
        let keypair = Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
        let item: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.wisp.nostr",
            kSecAttrAccount as String: "spark_seed_\(keypair.pubkey)",
        ]
        let unreadable = Data([0xff, 0xfe, 0xff])
        try #require(SecItemAdd(item.merging([kSecValueData as String: unreadable]) { $1 } as CFDictionary, nil) == errSecSuccess)
        defer { SecItemDelete(item as CFDictionary) }
        let store = WalletStore(keypair: keypair)

        #expect(await store.connectSpark(mnemonic: second) == false)

        #expect(store.phraseNotSaved == "Couldn't save this wallet on your phone, so nothing was changed.")
        #expect(store.mode == nil)
        #expect(WalletMode.load(for: keypair.pubkey) == nil)
        var stored: AnyObject?
        SecItemCopyMatching(item.merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &stored)
        #expect(stored as? Data == unreadable)
    }

    private final class FakeKeychain {
        var values: [String: String] = [:]
        var unreadable: Set<String> = []
        /// Whether to refuse this write. Gets the account.
        var refuses: (String) -> Bool = { _ in false }
        /// Reports success for these but stores nothing.
        var loses: (String) -> Bool = { _ in false }

        var items: KeychainItems {
            KeychainItems(
                read: { [self] in
                    if unreadable.contains($0) { throw KeychainItems.Failure() }
                    return values[$0]
                },
                write: { [self] value, account in
                    if refuses(account) { throw KeychainItems.Failure() }
                    if !loses(account) { values[account] = value }
                },
                delete: { [self] in values[$0] = nil }
            )
        }
    }

    private func expectUnchanged(_ keychain: FakeKeychain, from before: [String: String]) {
        #expect(throws: KeychainItems.Failure.self) {
            try WalletKeychain.saveSparkMnemonic(second, for: "a", in: keychain.items)
        }
        #expect(keychain.values == before)
    }

    @Test func oldPhraseCantBeRead_changesNothing() {
        let keychain = FakeKeychain()
        keychain.values = ["spark_seed_a": first]
        keychain.unreadable = ["spark_seed_a"]
        expectUnchanged(keychain, from: ["spark_seed_a": first])
    }

    @Test func oldPhraseCantBeKept_changesNothing() {
        let keychain = FakeKeychain()
        keychain.values = ["spark_seed_a": first]
        keychain.refuses = { $0.hasPrefix("spark_kept_") }
        expectUnchanged(keychain, from: ["spark_seed_a": first])
    }

    @Test func oldPhraseIsntReallyKept_changesNothing() {
        let keychain = FakeKeychain()
        keychain.values = ["spark_seed_a": first]
        keychain.loses = { $0.hasPrefix("spark_kept_") }
        expectUnchanged(keychain, from: ["spark_seed_a": first])
    }

    @Test func newPhraseCantBeSaved_changesNothing() {
        let keychain = FakeKeychain()
        keychain.values = ["spark_seed_a": first]
        keychain.refuses = { $0 == "spark_seed_a" }
        expectUnchanged(keychain, from: ["spark_seed_a": first])
    }

    /// If the old phrase is gone from its place after a failed save, the kept copy is the only one.
    @Test func failedSaveThatLostTheOldPhrase_keepsTheCopy() {
        let keychain = FakeKeychain()
        keychain.values = ["spark_seed_a": first]
        keychain.refuses = {
            guard $0 == "spark_seed_a" else { return false }
            keychain.values[$0] = nil
            return true
        }
        #expect(throws: KeychainItems.Failure.self) {
            try WalletKeychain.saveSparkMnemonic(second, for: "a", in: keychain.items)
        }
        #expect(Array(keychain.values.values) == [first])
    }
}
