import Foundation

/// Sign-ins that bring no private key: an npub or nprofile, or a remote signer. If the account
/// is already on this phone, they use it as it is. They never replace its key.
@MainActor
enum AccountSignIn {

    /// Signs in with an npub or nprofile. Use the returned keypair: it has the private key if
    /// the account was already here with one.
    static func watchOnly(pubkey: String, acceptance: TermsAcceptance) -> Keypair {
        let keypair = NostrKey.saveWatchOnly(pubkey: pubkey, acceptance: acceptance)
        if let text = message(for: keypair) { SuccessToast.shared.show(text, duration: 5) }
        return keypair
    }

    /// Signs in with the remote signer that just connected. If the account's private key is
    /// already here, the key is used and the new signer session is ended.
    static func remote(pubkey: String, acceptance: TermsAcceptance) async -> Keypair {
        let keypair = NostrKey.saveRemote(pubkey: pubkey, acceptance: acceptance)
        guard !keypair.privkey.isEmpty else { return keypair }
        if let text = message(for: keypair) { SuccessToast.shared.show(text, duration: 5) }
        await Nip46Manager.shared.endSession(pubkey: pubkey)
        return keypair
    }

    /// What to say when the account was already here, or nil for a new watch-only account.
    static func message(for keypair: Keypair) -> String? {
        if !keypair.privkey.isEmpty { return "Signed in with the key already on this phone." }
        if keypair.isRemote { return "Signed in with the signer you already connected." }
        return nil
    }
}
