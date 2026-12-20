import Foundation

/// Logging out of one account without losing the others on this phone.
@MainActor
enum AccountLogout {

    /// Removes `pubkey` and switches to the first other account whose key loads. Returns its
    /// keypair, or nil when there's none to switch to and the caller should show sign-in.
    ///
    /// The whole phone is wiped only when no other account is listed. A listed account whose
    /// key doesn't load is kept, because the key may only be unreadable right now.
    static func run(
        pubkey: String,
        deviceWipe: DeviceWipe,
        stopLiveState: @MainActor () async -> Void
    ) async -> Keypair? {
        let others = NostrKey.accounts().filter { $0 != pubkey }
        guard !others.isEmpty else {
            await deviceWipe.wipeEverything()
            return nil
        }
        for other in others {
            if let next = NostrKey.switchAccount(pubkey: other) {
                NostrKey.deleteAccount(pubkey: pubkey)
                return next
            }
        }
        NostrKey.deleteAccount(pubkey: pubkey)
        NostrKey.delete()
        await stopLiveState()
        return nil
    }
}
