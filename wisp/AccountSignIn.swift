import Foundation

/// Sign-ins that bring no private key: an npub or nprofile, or a remote signer. If the account
/// is already on this phone, they use it as it is. They never replace its key, and they throw
/// `NostrKey.KeyUnreadable` and change nothing when they can't tell whether it has one.
@MainActor
enum AccountSignIn {

    /// Signs in with an npub or nprofile. Use the returned keypair: it has the private key if
    /// the account was already here with one.
    static func watchOnly(pubkey: String, acceptance: TermsAcceptance) throws -> Keypair {
        let keypair = try NostrKey.saveWatchOnly(pubkey: pubkey, acceptance: acceptance)
        if let text = message(for: keypair) { SuccessToast.shared.show(text, duration: 5) }
        return keypair
    }

    /// Signs in with the remote signer that just connected. If the account's private key is
    /// already here, the key is used and the new signer session is ended.
    ///
    /// Throws `CancellationError` if the person has cancelled. Nothing waits after that check:
    /// once the account is the active one, the caller must switch the app to it.
    static func remote(pubkey: String, acceptance: TermsAcceptance) async throws -> Keypair {
        let signers = Nip46Manager.shared, new = signers.takeNewSession(pubkey: pubkey)
        do {
            if try NostrKey.storedWithPrivkey(pubkey: pubkey) != nil, let new { await signers.end(new) }
            try Task.checkCancellation()
            let keypair = try NostrKey.saveRemote(pubkey: pubkey, acceptance: acceptance)
            if keypair.privkey.isEmpty {
                if let new { signers.keep(new) }
            } else {
                Nip46SessionStore.delete(pubkey: pubkey)
                if let text = message(for: keypair) { SuccessToast.shared.show(text, duration: 5) }
            }
            return keypair
        } catch {
            if let new { await signers.end(new) }
            throw error
        }
    }

    /// What to say when the account was already here, or nil for a new watch-only account.
    static func message(for keypair: Keypair) -> String? {
        if !keypair.privkey.isEmpty { return "Signed in with the key already on this phone." }
        if keypair.isRemote { return "Signed in with the signer you already connected." }
        return nil
    }
}
