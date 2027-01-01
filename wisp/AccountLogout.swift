import Foundation

/// Logging out of one account without losing the others on this phone.
@MainActor
enum AccountLogout {

    /// Removes `pubkey` and switches to the first other account whose key loads. Returns its
    /// keypair, or nil when there's none to switch to and the caller should show sign-in.
    ///
    /// The whole phone is wiped only when no other account is listed. A listed account whose
    /// key doesn't load is kept, because the key may only be unreadable right now.
    static func run(pubkey: String, deviceWipe: DeviceWipe) async -> Keypair? {
        let others = NostrKey.accounts().filter { $0 != pubkey }
        guard !others.isEmpty else {
            await deviceWipe.wipeEverything()
            return nil
        }
        for other in others {
            if let next = NostrKey.switchAccount(pubkey: other) {
                await clear(pubkey)
                return next
            }
        }
        NostrKey.deleteAccount(pubkey: pubkey)
        NostrKey.delete()
        await deviceWipe.stopLiveState()
        await clear(pubkey)
        return nil
    }

    /// What the account leaves on this phone, except a Spark wallet's recovery phrase, which may
    /// exist nowhere else. With the phrase stays the setting that shows its wallet after logging
    /// back in.
    private static func clear(_ pubkey: String) async {
        NostrKey.deleteAccount(pubkey: pubkey)
        WalletKeychain.deleteNwcUri(for: pubkey)
        let usesSpark = WalletMode.load(for: pubkey) == .spark
        AccountDeletion.sweepDefaults(pubkey: pubkey)
        if usesSpark { WalletMode.save(.spark, for: pubkey) }
        AccountDeletion.removeSocialGraphFiles(pubkey: pubkey)
        BiteShots.forget(pubkey)
        await DmStore.shared.deleteAllForOwner(pubkey)
        await GroupStore.shared.wipe(ownerPubkey: pubkey)
    }
}
