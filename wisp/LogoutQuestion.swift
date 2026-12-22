import Foundation

/// The text of the question asked before logging out.
enum LogoutQuestion {

    static let messagesDeleted = "This account\u{2019}s private and group messages will be deleted from this device, and some may not come back."

    enum Account { case signerApp, watchOnly, key, keyAndWallet }

    static func text(for account: Account, hasSavedMessages: Bool) -> String {
        let question = base(account)
        guard hasSavedMessages, account != .watchOnly else { return question }
        return question + "\n\n" + messagesDeleted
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
            backUpKey
        case .keyAndWallet:
            backUpKey + "\n\nBack up your wallet recovery phrase. Without it, your funds cannot be recovered."
        }
    }

    private static let backUpKey = "This removes the account from this device. If you created it with Continue with Apple, you can restore it with Apple and your PIN. Otherwise you\u{2019}ll need your private key (nsec), so back it up before logging out."
}
