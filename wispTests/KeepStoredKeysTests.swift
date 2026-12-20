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
        var wipes = 0
        var stops = 0
        func wipeEverything() async { wipes += 1 }
        func stopLiveState() async { stops += 1 }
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
        let next = await AccountLogout.run(pubkey: pubkey, deviceWipe: wipe)
        return (next, wipe.wipes, wipe.stops)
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

    // MARK: - Deleting an account

    private struct NoBackups: ICloudBackupStore {
        func listBackups() async throws -> [KeychainBackupService.BackupFile] { [] }
        func deleteBackup(backupID: String) async throws {}
    }

    /// What an account leaves behind besides its key. `saveSparkMnemonic` gets a made-up phrase.
    private func addWallet(to pubkey: String) {
        WalletKeychain.saveSparkMnemonic("made up phrase for \(pubkey)", for: pubkey)
        WalletKeychain.saveNwcUri("nostr+walletconnect://\(pubkey)", for: pubkey)
        UserDefaults.standard.set(true, forKey: "wallet_mode_\(pubkey)")
    }

    private func hasWallet(_ pubkey: String) -> Bool {
        WalletKeychain.loadSparkMnemonic(for: pubkey) == "made up phrase for \(pubkey)"
            && WalletKeychain.loadNwcUri(for: pubkey) != nil
            && UserDefaults.standard.bool(forKey: "wallet_mode_\(pubkey)")
    }

    private func hasAnyWallet(_ pubkey: String) -> Bool {
        WalletKeychain.loadSparkMnemonic(for: pubkey) != nil
            || WalletKeychain.loadNwcUri(for: pubkey) != nil
            || UserDefaults.standard.object(forKey: "wallet_mode_\(pubkey)") != nil
    }

    private func removeWallet(of pubkey: String) {
        WalletKeychain.deleteSparkMnemonic(for: pubkey)
        WalletKeychain.deleteNwcUri(for: pubkey)
        UserDefaults.standard.removeObject(forKey: "wallet_mode_\(pubkey)")
    }

    /// Picks the next account the way the Delete Account screen does.
    private func deleteAccount(_ pubkey: String, wipe: RecordingWipe) async throws -> Keypair? {
        try await AccountDeletion.delete(
            pubkey: pubkey,
            backupIDs: [],
            handOffTo: NostrKey.accounts().first { $0 != pubkey && NostrKey.loadAccount(pubkey: $0) != nil },
            backups: NoBackups(),
            deviceWipe: wipe
        )
    }

    @Test func deletion_whenNoOtherAccountLoads_keepsEverythingOfTheirs() async throws {
        try await isolated {
            let unloadable = try newKeypair(), doomed = try newKeypair()
            listWithoutKey(unloadable.pubkey)
            addWallet(to: unloadable.pubkey)
            defer { removeWallet(of: unloadable.pubkey) }
            NostrKey.save(doomed, acceptance: acceptance)
            addWallet(to: doomed.pubkey)

            let wipe = RecordingWipe()
            let next = try await deleteAccount(doomed.pubkey, wipe: wipe)

            #expect(next == nil)
            #expect(wipe.wipes == 0)
            #expect(wipe.stops == 1)
            #expect(NostrKey.accounts() == [unloadable.pubkey])
            #expect(hasWallet(unloadable.pubkey))
            #expect(NostrKey.load() == nil)
            #expect(NostrKey.loadAccount(pubkey: doomed.pubkey) == nil)
            #expect(!hasAnyWallet(doomed.pubkey))
        }
    }

    @Test func deletion_skipsAnAccountThatDoesNotLoad_andKeepsTheRest() async throws {
        try await isolated {
            let unloadable = try newKeypair(), keeper = try newKeypair(), doomed = try newKeypair()
            listWithoutKey(unloadable.pubkey)
            addWallet(to: unloadable.pubkey)
            NostrKey.save(keeper, acceptance: acceptance)
            addWallet(to: keeper.pubkey)
            defer { removeWallet(of: unloadable.pubkey); removeWallet(of: keeper.pubkey) }
            NostrKey.save(doomed, acceptance: acceptance)
            addWallet(to: doomed.pubkey)

            let wipe = RecordingWipe()
            let next = try await deleteAccount(doomed.pubkey, wipe: wipe)

            #expect(next == keeper)
            #expect(wipe.wipes == 0)
            #expect(NostrKey.load() == keeper)
            #expect(NostrKey.accounts() == [unloadable.pubkey, keeper.pubkey])
            #expect(hasWallet(unloadable.pubkey) && hasWallet(keeper.pubkey))
            #expect(NostrKey.loadAccount(pubkey: doomed.pubkey) == nil)
            #expect(!hasAnyWallet(doomed.pubkey))
        }
    }

    @Test func deletion_ofTheOnlyAccount_wipesThePhone() async throws {
        try await isolated {
            let only = try newKeypair()
            NostrKey.save(only, acceptance: acceptance)

            let wipe = RecordingWipe()
            let next = try await deleteAccount(only.pubkey, wipe: wipe)

            #expect(next == nil)
            #expect(wipe.wipes == 1)
            #expect(NostrKey.loadAccount(pubkey: only.pubkey) == nil)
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
