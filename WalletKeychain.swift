import Foundation
import Security

/// Keychain helpers for wallet credentials. Mirrors `NostrKey`'s pattern:
/// generic password, service `com.wisp.nostr`, account name keyed by pubkey,
/// `WhenUnlockedThisDeviceOnly`. An NWC URI is deleted-then-added on update; a wallet
/// phrase never is, see `saveSparkMnemonic`.
enum WalletKeychain {
    fileprivate static let service = "com.wisp.nostr"

    // MARK: - NWC connection URI

    static func saveNwcUri(_ uri: String, for pubkey: String) {
        save(value: uri, account: "nwc_\(pubkey)")
    }

    static func loadNwcUri(for pubkey: String) -> String? {
        load(account: "nwc_\(pubkey)")
    }

    static func deleteNwcUri(for pubkey: String) {
        delete(account: "nwc_\(pubkey)")
    }

    // MARK: - Spark mnemonic

    /// Make `mnemonic` this account's phrase. A different phrase already stored may be the only
    /// copy of a wallet's money, so it is first kept under its own name.
    ///
    /// Throws if the old phrase can't be read or kept, or the new one can't be saved. The stored
    /// phrase is then still the old one.
    static func saveSparkMnemonic(_ mnemonic: String, for pubkey: String, in items: KeychainItems = .live) throws {
        let current = "spark_seed_\(pubkey)"
        let old = try items.read(current)
        var kept: String?
        if let old {
            if Nip78Backup.normalizeMnemonic(old) == Nip78Backup.normalizeMnemonic(mnemonic) { return }
            let name = keptAccount(old, for: pubkey)
            if try items.read(name) != old {
                try items.write(old, name)
                kept = name
            }
            guard try items.read(name) == old else { throw KeychainItems.Failure() }
        }
        do {
            try items.write(mnemonic, current)
        } catch {
            // Undo the copy, but only while the old phrase is certainly still in its place.
            if let kept, let still = try? items.read(current), still == old { items.delete(kept) }
            throw error
        }
        // Now the current phrase, so "Remove wallet" must be able to remove it.
        items.delete(keptAccount(mnemonic, for: pubkey))
    }

    static func loadSparkMnemonic(for pubkey: String) -> String? {
        load(account: "spark_seed_\(pubkey)")
    }

    /// Removes the current phrase. Phrases kept by `saveSparkMnemonic` stay.
    static func deleteSparkMnemonic(for pubkey: String) {
        delete(account: "spark_seed_\(pubkey)")
    }

    private static func keptPrefix(for pubkey: String) -> String { "spark_kept_\(pubkey)_" }

    private static func keptAccount(_ mnemonic: String, for pubkey: String) -> String {
        keptPrefix(for: pubkey) + Nip78Backup.computeWalletId(mnemonic)
    }

    /// Phrases a later one took the place of.
    static func keptSparkMnemonics(for pubkey: String) -> [String] {
        accounts(withPrefix: keptPrefix(for: pubkey)).compactMap(load)
    }

    static func deleteKeptSparkMnemonics(for pubkey: String) {
        accounts(withPrefix: keptPrefix(for: pubkey)).forEach(delete)
    }

    // MARK: - Internals

    private static func accounts(withPrefix prefix: String) -> [String] {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitAll
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let items = result as? [[String: Any]] else { return [] }
        return items.compactMap { $0[kSecAttrAccount as String] as? String }.filter { $0.hasPrefix(prefix) }
    }

    private static func save(value: String, account: String) {
        guard let data = value.data(using: .utf8) else { return }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
        var add = query
        add[kSecValueData as String] = data
        add[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        SecItemAdd(add as CFDictionary, nil)
    }

    private static func load(account: String) -> String? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func delete(account: String) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}

/// The keychain calls `saveSparkMnemonic` makes, so tests can have one fail.
struct KeychainItems {
    struct Failure: Error {}

    /// Nil only if there's no such item. Throws if there is one that can't be read.
    var read: (_ account: String) throws -> String?
    /// Adds the item or changes its value. Never deletes it first, so a failure leaves the old value.
    var write: (_ value: String, _ account: String) throws -> Void
    var delete: (_ account: String) -> Void

    static let live = KeychainItems(
        read: { account in
            var query = item(account)
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: AnyObject?
            let status = SecItemCopyMatching(query as CFDictionary, &result)
            if status == errSecItemNotFound { return nil }
            guard status == errSecSuccess, let data = result as? Data,
                  let value = String(data: data, encoding: .utf8) else { throw Failure() }
            return value
        },
        write: { value, account in
            let values: [String: Any] = [
                kSecValueData as String: Data(value.utf8),
                kSecAttrAccessible as String: kSecAttrAccessibleWhenUnlockedThisDeviceOnly
            ]
            var status = SecItemUpdate(item(account) as CFDictionary, values as CFDictionary)
            if status == errSecItemNotFound {
                status = SecItemAdd(item(account).merging(values) { $1 } as CFDictionary, nil)
            }
            guard status == errSecSuccess else { throw Failure() }
        },
        delete: { account in SecItemDelete(item(account) as CFDictionary) }
    )

    private static func item(_ account: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: WalletKeychain.service,
            kSecAttrAccount as String: account
        ]
    }
}
