import Foundation
import Security

/// The text of the question asked before logging out.
enum LogoutQuestion {

    static let messagesDeleted = "This account\u{2019}s private and group messages will be deleted from this device, and some may not come back."

    enum Account { case signerApp, watchOnly, key }

    static let backUpPhrase = "Back up your wallet recovery phrase. Without it, your funds cannot be recovered."

    static func text(for account: Account, hasWalletPhrase: Bool, hasSavedMessages: Bool) -> String {
        var parts = [base(account)]
        if hasWalletPhrase { parts.append(backUpPhrase) }
        if hasSavedMessages, account != .watchOnly { parts.append(messagesDeleted) }
        return parts.joined(separator: "\n\n")
    }

    /// Whether a Spark wallet's phrase is stored for this account, connected or not. Also true when
    /// the keychain can't tell or the phrase is damaged: only "no such item" means there's none.
    static func hasWalletPhrase(_ pubkey: String, find: (CFDictionary) -> OSStatus = { SecItemCopyMatching($0, nil) }) -> Bool {
        find([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.wisp.nostr",
            kSecAttrAccount as String: "spark_seed_\(pubkey)"
        ] as CFDictionary) != errSecItemNotFound
    }

    /// True when the messages can't be read, so the member is told before they're gone.
    static func hasSavedMessages(_ pubkey: String) async -> Bool {
        if await DmStore.shared.hasMessages(ownerPubkey: pubkey) { return true }
        return await GroupStore.shared.hasMessages(ownerPubkey: pubkey)
    }

    private static func base(_ account: Account) -> String {
        switch account {
        case .signerApp:
            // The key never lived here, and logging out ends the signer session (endSession tells
            // the signer, then the app key is deleted), so the backup warnings don't apply.
            "Your private key stays in your signer app, and logging out ends the session there too. Sign back in with a fresh bunker link from your signer app anytime."
        case .watchOnly:
            "Sign back in with your npub anytime to resume watching this account."
        case .key:
            "This removes the account from this device. If you created it with Continue with Apple, you can restore it with Apple and your PIN. Otherwise you\u{2019}ll need your private key (nsec), so back it up before logging out."
        }
    }
}
