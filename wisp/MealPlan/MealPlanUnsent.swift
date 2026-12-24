import CryptoKit
import Foundation

/// Planner changes that no relay has confirmed yet, kept on the phone so closing the
/// app doesn't lose them. One encrypted entry per account, under a random key of its
/// own in the keychain. That isn't the cook's Nostr key, so a signer app isn't needed
/// to read it.
enum MealPlanUnsent {

    /// Everything needed to go on with one week as if the app had never closed.
    nonisolated struct Week: Codable, Equatable {
        /// The version the edits were made on, needed to notice that another device
        /// changed the same meal.
        var base: MealPlanJSON.Object
        /// The signed event `base` came from. Nil when the week didn't exist yet.
        var record: String?
        var edits: [PlannerEdit]
        var sent: [Sent]
        /// The signer said no, so it isn't asked again until the cook taps Retry.
        var signerRefused: Bool
        /// The version the cook is being asked about.
        var newer: Newer?
    }

    nonisolated struct Newer: Codable, Equatable {
        /// The signed event `plan` came from.
        var record: String
        var plan: MealPlanJSON.Object
    }

    /// A save that was sent but never confirmed. A relay may have it after all.
    nonisolated struct Sent: Codable, Equatable {
        /// The signed event's id, which is how it's recognized when a relay has it.
        var id: String
        var createdAt: Int
        var plan: MealPlanJSON.Object
    }

    /// Something is stored, but can't be read right now (the phone is locked, say).
    nonisolated struct Unreadable: Error {}

    private nonisolated struct Contents: Codable {
        static let version = 1
        var version = Contents.version
        var weeks: [String: Week]
    }

    /// Ends in the pubkey, so `AccountDeletion.sweepDefaults` removes it too.
    static func key(_ pubkey: String) -> String { "mealplan_unsent_\(pubkey)" }
    static func keychainAccount(_ pubkey: String) -> String { "mealplan_unsent_key_\(pubkey)" }

    static func exists(_ pubkey: String, defaults: UserDefaults = .standard) -> Bool {
        defaults.data(forKey: key(pubkey)) != nil
    }

    /// Before logging out deletes it: is there anything, and can it be saved first?
    static func state(
        _ pubkey: String, defaults: UserDefaults = .standard, keychain: KeychainItems = .live
    ) -> PlannerSession.Unsent {
        guard exists(pubkey, defaults: defaults) else { return .none }
        let weeks = try? load(pubkey, defaults: defaults, keychain: keychain)
        return weeks?.isEmpty == false ? .unsaved : .unopened
    }

    /// Throws `Unreadable` when it may work later. An entry that can never be read
    /// again, because its key is gone, counts as nothing.
    static func load(
        _ pubkey: String, defaults: UserDefaults = .standard, keychain: KeychainItems = .live
    ) throws -> [String: Week] {
        guard let sealed = defaults.data(forKey: key(pubkey)) else { return [:] }
        let stored: String?
        do { stored = try keychain.read(keychainAccount(pubkey)) } catch { throw Unreadable() }
        guard let secret = stored.flatMap(symmetricKey),
              let box = try? AES.GCM.SealedBox(combined: sealed),
              let data = try? AES.GCM.open(box, using: secret, authenticating: Data(pubkey.utf8)) else { return [:] }
        return decode(data)
    }

    /// Replaces what's stored. With no weeks left, the entry is removed. Returns false,
    /// and leaves what's stored alone, if it can't be encrypted.
    @discardableResult
    static func save(
        _ weeks: [String: Week], for pubkey: String, defaults: UserDefaults = .standard,
        keychain: KeychainItems = .live
    ) -> Bool {
        guard !weeks.isEmpty else {
            defaults.removeObject(forKey: key(pubkey))
            return true
        }
        guard let data = encode(weeks), let secret = try? makeKey(pubkey, keychain),
              let sealed = try? AES.GCM.seal(data, using: secret, authenticating: Data(pubkey.utf8)).combined else {
            return false
        }
        defaults.set(sealed, forKey: key(pubkey))
        return true
    }

    /// The account left this phone.
    static func forget(_ pubkey: String, defaults: UserDefaults = .standard, keychain: KeychainItems = .live) {
        defaults.removeObject(forKey: key(pubkey))
        keychain.delete(keychainAccount(pubkey))
    }

    static func encode(_ weeks: [String: Week]) -> Data? { try? JSONEncoder().encode(Contents(weeks: weeks)) }

    static func decode(_ data: Data) -> [String: Week] {
        guard let contents = try? JSONDecoder().decode(Contents.self, from: data),
              contents.version == Contents.version else { return [:] }
        return contents.weeks
    }

    // MARK: - Internals

    private nonisolated static func symmetricKey(_ stored: String) -> SymmetricKey? {
        Data(base64Encoded: stored).flatMap { $0.count == 32 ? SymmetricKey(data: $0) : nil }
    }

    /// Makes a key only when the keychain says there is none.
    private static func makeKey(_ pubkey: String, _ keychain: KeychainItems) throws -> SymmetricKey {
        if let known = try keychain.read(keychainAccount(pubkey)).flatMap(symmetricKey) { return known }
        let new = SymmetricKey(size: .bits256)
        try keychain.write(new.withUnsafeBytes { Data($0) }.base64EncodedString(), keychainAccount(pubkey))
        return new
    }
}
