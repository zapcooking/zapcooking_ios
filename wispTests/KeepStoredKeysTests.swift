import Foundation
import Testing
@testable import wisp

/// Logging out and signing in never delete another account's key, or the key of the account
/// being signed in to (#300). Every key here is made up for the test.
@MainActor
@Suite(.serialized)
struct KeepStoredKeysTests {

    private let acceptance = TermsAcceptance(
        version: TermsAcceptance.currentVersion,
        acceptedAt: Date(timeIntervalSince1970: 1_790_000_000)
    )

    final class RecordingWipe: DeviceWipe {
        var calls = 0
        func wipeEverything() async { calls += 1 }
    }

    private func newKeypair() throws -> Keypair {
        let priv = Schnorr.randomPrivkey()
        return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
    }

    /// Run `body` with no accounts listed, then remove what it added and put the test host's
    /// account list and active key back.
    private func isolated(_ body: () async throws -> Void) async throws {
        let priorAccounts = NostrKey.accounts()
        let priorActive = NostrKey.load()
        UserDefaults.standard.set([String](), forKey: "wisp_accounts")
        let result: Result<Void, Error>
        do { result = .success(try await body()) } catch { result = .failure(error) }
        for pubkey in NostrKey.accounts() { NostrKey.deleteAccount(pubkey: pubkey) }
        NostrKey.delete()
        UserDefaults.standard.set(priorAccounts, forKey: "wisp_accounts")
        if let priorActive { _ = NostrKey.switchAccount(pubkey: priorActive.pubkey) }
        try result.get()
    }

    /// In the account list, with no key in the keychain.
    private func listWithoutKey(_ pubkey: String) {
        NostrKey.registerInAccountList(pubkey)
    }

    /// What `Nip46Manager` saves before the app saves the account.
    private func connectSigner(for pubkey: String) {
        Nip46SessionStore.save(Nip46Session(
            userPubkey: pubkey,
            appPrivkeyHex: String(repeating: "1", count: 64),
            appPubkey: String(repeating: "2", count: 64),
            signerPubkey: String(repeating: "3", count: 64),
            relays: ["wss://relay.example"],
            bunkerURI: "bunker://example",
            createdAt: 1_790_000_000
        ))
    }

    // MARK: - Logging out

    private func logOut(_ pubkey: String) async -> (next: Keypair?, wipes: Int, stops: Int) {
        let wipe = RecordingWipe()
        var stops = 0
        let next = await AccountLogout.run(pubkey: pubkey, deviceWipe: wipe, stopLiveState: { stops += 1 })
        return (next, wipe.calls, stops)
    }

    @Test func logout_skipsAnAccountThatDoesNotLoad_andKeepsTheRest() async throws {
        try await isolated {
            let unloadable = try newKeypair(), keeper = try newKeypair(), leaving = try newKeypair()
            listWithoutKey(unloadable.pubkey)
            NostrKey.save(keeper, acceptance: acceptance)
            NostrKey.save(leaving, acceptance: acceptance)

            let result = await logOut(leaving.pubkey)

            #expect(result.next == keeper)
            #expect(result.wipes == 0)
            #expect(NostrKey.load() == keeper)
            #expect(NostrKey.loadAccount(pubkey: keeper.pubkey) == keeper)
            #expect(NostrKey.loadAccount(pubkey: leaving.pubkey) == nil)
            #expect(NostrKey.accounts() == [unloadable.pubkey, keeper.pubkey])
        }
    }

    @Test func logout_whenNoOtherAccountLoads_removesOnlyThisOne() async throws {
        try await isolated {
            let unloadable = try newKeypair(), leaving = try newKeypair()
            listWithoutKey(unloadable.pubkey)
            NostrKey.save(leaving, acceptance: acceptance)

            let result = await logOut(leaving.pubkey)

            #expect(result.next == nil)
            #expect(result.wipes == 0)
            #expect(result.stops == 1)
            #expect(NostrKey.load() == nil)
            #expect(NostrKey.loadAccount(pubkey: leaving.pubkey) == nil)
            #expect(NostrKey.accounts() == [unloadable.pubkey])
        }
    }

    @Test func logout_ofTheOnlyAccount_wipesThePhone() async throws {
        try await isolated {
            let only = try newKeypair()
            NostrKey.save(only, acceptance: acceptance)

            let result = await logOut(only.pubkey)

            #expect(result.next == nil)
            #expect(result.wipes == 1)
        }
    }

    // MARK: - Signing in to an account that's already here

    @Test func npub_keepsAStoredKey_andMakesItActive() async throws {
        try await isolated {
            let stored = try newKeypair(), other = try newKeypair()
            NostrKey.save(stored, acceptance: acceptance)
            NostrKey.save(other, acceptance: acceptance)

            let keypair = AccountSignIn.watchOnly(pubkey: stored.pubkey, acceptance: acceptance)

            #expect(keypair == stored)
            #expect(NostrKey.load() == stored)
            #expect(NostrKey.loadAccount(pubkey: stored.pubkey) == stored)
            #expect(!NostrKey.isWatchOnly(pubkey: stored.pubkey))
            #expect(AccountSignIn.message(for: keypair) == "Signed in with the key already on this phone.")
        }
    }

    @Test func remoteSigner_keepsAStoredKey_andEndsTheNewSession() async throws {
        try await isolated {
            let stored = try newKeypair()
            NostrKey.save(stored, acceptance: acceptance)
            connectSigner(for: stored.pubkey)

            let keypair = await AccountSignIn.remote(pubkey: stored.pubkey, acceptance: acceptance)

            #expect(keypair == stored)
            #expect(NostrKey.load() == stored)
            #expect(NostrKey.loadAccount(pubkey: stored.pubkey) == stored)
            #expect(!Nip46SessionStore.isRemoteAccount(pubkey: stored.pubkey))
        }
    }

    @Test func npub_keepsARemoteSignerAccount() async throws {
        try await isolated {
            let pubkey = try newKeypair().pubkey
            connectSigner(for: pubkey)
            _ = await AccountSignIn.remote(pubkey: pubkey, acceptance: acceptance)

            let keypair = AccountSignIn.watchOnly(pubkey: pubkey, acceptance: acceptance)

            #expect(keypair.isRemote)
            #expect(!NostrKey.isWatchOnly(pubkey: pubkey))
            #expect(Nip46SessionStore.load(pubkey: pubkey) != nil)
            #expect(AccountSignIn.message(for: keypair) == "Signed in with the signer you already connected.")
        }
    }

    @Test func nsec_upgradesAWatchOnlyAccount() async throws {
        try await isolated {
            let keypair = try newKeypair()
            _ = AccountSignIn.watchOnly(pubkey: keypair.pubkey, acceptance: acceptance)
            NostrKey.save(keypair, acceptance: acceptance)

            #expect(NostrKey.load() == keypair)
            #expect(NostrKey.loadAccount(pubkey: keypair.pubkey) == keypair)
            #expect(!NostrKey.isWatchOnly(pubkey: keypair.pubkey))
        }
    }

    // MARK: - Signing in to a new account

    @Test func newNpub_isWatchOnly() async throws {
        try await isolated {
            let pubkey = try newKeypair().pubkey
            let keypair = AccountSignIn.watchOnly(pubkey: pubkey, acceptance: acceptance)

            #expect(keypair == Keypair(privkey: "", pubkey: pubkey))
            #expect(NostrKey.load() == keypair)
            #expect(NostrKey.isWatchOnly(pubkey: pubkey))
            #expect(AccountSignIn.message(for: keypair) == nil)
        }
    }

    @Test func newRemoteSigner_works_alsoAfterBrowsingTheNpub() async throws {
        try await isolated {
            let pubkey = try newKeypair().pubkey
            _ = AccountSignIn.watchOnly(pubkey: pubkey, acceptance: acceptance)
            connectSigner(for: pubkey)
            let keypair = await AccountSignIn.remote(pubkey: pubkey, acceptance: acceptance)

            #expect(keypair.isRemote)
            #expect(NostrKey.load() == keypair)
            #expect(!NostrKey.isWatchOnly(pubkey: pubkey))
            #expect(Nip46SessionStore.load(pubkey: pubkey) != nil)
        }
    }
}
