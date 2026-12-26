import Foundation
import Network
import Security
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

    /// A signer session saved earlier.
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

    /// What logging out has to remove, apart from the key. Every value is made up.
    private func addLeftovers(to pubkey: String) async throws {
        try FileManager.default.createDirectory(at: graph(pubkey).deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("graph".utf8).write(to: graph(pubkey))
        try FileManager.default.createDirectory(at: BiteShots.folder(for: pubkey), withIntermediateDirectories: true)
        try Data("shot".utf8).write(to: shot(pubkey))
        UserDefaults.standard.set("profile", forKey: "profile_\(pubkey)")
        await DmStore.shared.enqueue(ownerPubkey: pubkey, conversationKey: "c", msg: DmMessage(
            id: "wrap:1", senderPubkey: "s", content: "made up", createdAt: 1, giftWrapId: "wrap",
            rumorId: "rumor", replyToId: nil, participants: ["s"]
        ))
    }

    private func graph(_ pubkey: String) -> URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("wisp/social_graph_\(pubkey).db")
    }

    private func shot(_ pubkey: String) -> URL { BiteShots.folder(for: pubkey).appendingPathComponent("1.mov") }

    private func savedMessages(_ pubkey: String) async -> Int {
        await DmStore.shared.loadAll(ownerPubkey: pubkey).count
    }

    private func leftoverSettings(_ pubkey: String) -> [String] {
        UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasSuffix("_\(pubkey)") }
    }

    @Test func logout_removesWhatTheAccountLeaves_butNotItsWalletPhrase() async throws {
        for keeperLoads in [true, false] {
            try await isolated {
                let keeper = try newKeypair(), leaving = try newKeypair()
                if keeperLoads { NostrKey.save(keeper, acceptance: acceptance) } else { listWithoutKey(keeper.pubkey) }
                NostrKey.save(leaving, acceptance: acceptance)
                for pubkey in [keeper.pubkey, leaving.pubkey] {
                    addWallet(to: pubkey)
                    WalletMode.save(.spark, for: pubkey)
                    try await addLeftovers(to: pubkey)
                }

                _ = await logOut(leaving.pubkey)
                // Past the delay after which waiting messages are saved.
                try await Task.sleep(for: .milliseconds(500))

                #expect(WalletKeychain.loadNwcUri(for: leaving.pubkey) == nil)
                #expect(!FileManager.default.fileExists(atPath: graph(leaving.pubkey).path))
                #expect(!FileManager.default.fileExists(atPath: shot(leaving.pubkey).path))
                #expect(await savedMessages(leaving.pubkey) == 0)
                #expect(leftoverSettings(leaving.pubkey) == ["wallet_mode_\(leaving.pubkey)"])
                #expect(WalletMode.load(for: leaving.pubkey) == .spark)
                #expect(WalletKeychain.loadSparkMnemonic(for: leaving.pubkey) == "made up phrase for \(leaving.pubkey)")

                #expect(WalletKeychain.loadNwcUri(for: keeper.pubkey) != nil)
                #expect(FileManager.default.fileExists(atPath: graph(keeper.pubkey).path))
                #expect(FileManager.default.fileExists(atPath: shot(keeper.pubkey).path))
                #expect(await savedMessages(keeper.pubkey) == 1)
                #expect(leftoverSettings(keeper.pubkey).contains("profile_\(keeper.pubkey)"))
                for pubkey in [keeper.pubkey, leaving.pubkey] {
                    removeWallet(of: pubkey)
                    await AccountDeletion.clearAccount(pubkey: pubkey)
                }
            }
        }
    }

    @Test func logout_forgetsAWalletConnection() async throws {
        try await isolated {
            let keeper = try newKeypair(), leaving = try newKeypair()
            NostrKey.save(keeper, acceptance: acceptance)
            NostrKey.save(leaving, acceptance: acceptance)
            WalletKeychain.saveNwcUri("nostr+walletconnect://made-up", for: leaving.pubkey)
            WalletMode.save(.nwc, for: leaving.pubkey)

            _ = await logOut(leaving.pubkey)

            #expect(WalletKeychain.loadNwcUri(for: leaving.pubkey) == nil)
            #expect(leftoverSettings(leaving.pubkey).isEmpty)
        }
    }

    @Test func wipingTheKeychain_alsoForgetsTheKeyInMemory() async throws {
        try await isolated {
            NostrKey.save(try newKeypair(), acceptance: acceptance)
            #expect(NostrKey.load() != nil)

            AppDataWipe.wipeKeychain(services: [])

            #expect(NostrKey.load() == nil)
        }
    }

    @Test func logoutQuestion_saysMessagesAreDeleted_exceptWhenWatching() {
        for account in [LogoutQuestion.Account.signerApp, .key] {
            let before = LogoutQuestion.text(for: account, hasWalletPhrase: true, hasSavedMessages: false)
            #expect(!before.contains(LogoutQuestion.messagesDeleted))
            #expect(LogoutQuestion.text(for: account, hasWalletPhrase: true, hasSavedMessages: true) == before + "\n\n" + LogoutQuestion.messagesDeleted)
        }
        #expect(LogoutQuestion.text(for: .watchOnly, hasWalletPhrase: false, hasSavedMessages: true)
            == LogoutQuestion.text(for: .watchOnly, hasWalletPhrase: false, hasSavedMessages: false))
    }

    @Test func logoutQuestion_warnsAboutAWalletPhrase_wheneverOneIsStored() {
        for account in [LogoutQuestion.Account.signerApp, .watchOnly, .key] {
            let without = LogoutQuestion.text(for: account, hasWalletPhrase: false, hasSavedMessages: false)
            #expect(!without.contains(LogoutQuestion.backUpPhrase))
            #expect(LogoutQuestion.text(for: account, hasWalletPhrase: true, hasSavedMessages: false) == without + "\n\n" + LogoutQuestion.backUpPhrase)
        }

        let pubkey = "phrase-\(UUID().uuidString)"
        #expect(!LogoutQuestion.hasWalletPhrase(pubkey))
        // An NWC wallet in use, and a stored phrase that isn't even text.
        WalletMode.save(.nwc, for: pubkey)
        SecItemAdd([
            kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.wisp.nostr",
            kSecAttrAccount as String: "spark_seed_\(pubkey)", kSecValueData as String: Data([0xff, 0xfe, 0xff]),
        ] as CFDictionary, nil)
        #expect(LogoutQuestion.hasWalletPhrase(pubkey))
        removeWallet(of: pubkey)
        #expect(!LogoutQuestion.hasWalletPhrase(pubkey))

        #expect(LogoutQuestion.hasWalletPhrase(pubkey, find: { _ in errSecInteractionNotAllowed }))
    }

    @Test func logoutQuestion_countsPrivateAndGroupMessages_ofThisAccountOnly() async throws {
        let dms = "dms-\(UUID().uuidString)", groups = "groups-\(UUID().uuidString)", none = "none-\(UUID().uuidString)"
        let relay = "wss://made-up.example"
        try await addLeftovers(to: dms)
        await GroupStore.shared.upsertMeta(ownerPubkey: groups, room: GroupRoom(groupId: "g", relayUrl: relay))
        await GroupStore.shared.enqueueMessage(ownerPubkey: groups, relayUrl: relay, groupId: "g", message: GroupMessage(
            id: UUID().uuidString, senderPubkey: "s", content: "made up", createdAt: 1
        ))

        // Before the messages are written, and after.
        for wait in [0, 500] {
            try await Task.sleep(for: .milliseconds(wait))
            #expect(await LogoutQuestion.hasSavedMessages(dms))
            #expect(await LogoutQuestion.hasSavedMessages(groups))
            #expect(await !LogoutQuestion.hasSavedMessages(none))
        }

        for pubkey in [dms, groups] {
            await AccountDeletion.clearAccount(pubkey: pubkey)
            #expect(await !LogoutQuestion.hasSavedMessages(pubkey))
        }
    }

    @Test func removingAnAccountsGroups_dropsMessagesStillWaitingToBeSaved() async throws {
        let owner = "leaving-\(UUID().uuidString)", other = "staying-\(UUID().uuidString)"
        let store = GroupStore.shared, relay = "wss://made-up.example"
        for pubkey in [owner, other] {
            await store.upsertMeta(ownerPubkey: pubkey, room: GroupRoom(groupId: "g", relayUrl: relay))
            await store.enqueueMessage(ownerPubkey: pubkey, relayUrl: relay, groupId: "g", message: GroupMessage(
                id: UUID().uuidString, senderPubkey: "s", content: "made up", createdAt: 1
            ))
        }

        await store.wipe(ownerPubkey: owner)
        try await Task.sleep(for: .milliseconds(500))

        #expect(await store.loadMessages(ownerPubkey: owner, relayUrl: relay, groupId: "g").isEmpty)
        #expect(await store.loadMessages(ownerPubkey: other, relayUrl: relay, groupId: "g").count == 1)
        await store.wipe(ownerPubkey: other)
    }

    // MARK: - Deleting an account

    private struct NoBackups: ICloudBackupStore {
        func listBackups() async throws -> [KeychainBackupService.BackupFile] { [] }
        func deleteBackup(backupID: String) async throws {}
    }

    /// What an account leaves behind besides its key. `saveSparkMnemonic` gets a made-up phrase.
    private func addWallet(to pubkey: String) {
        try? WalletKeychain.saveSparkMnemonic("made up phrase for \(pubkey)", for: pubkey)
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

            let keypair = try AccountSignIn.watchOnly(pubkey: stored.pubkey, acceptance: acceptance)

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

            let keypair = try await AccountSignIn.remote(pubkey: stored.pubkey, acceptance: acceptance)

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
            _ = try await AccountSignIn.remote(pubkey: pubkey, acceptance: acceptance)

            let keypair = try AccountSignIn.watchOnly(pubkey: pubkey, acceptance: acceptance)

            #expect(keypair.isRemote)
            #expect(!NostrKey.isWatchOnly(pubkey: pubkey))
            #expect(Nip46SessionStore.load(pubkey: pubkey) != nil)
            #expect(AccountSignIn.message(for: keypair) == "Signed in with the signer you already connected.")
        }
    }

    @Test func nsec_upgradesAWatchOnlyAccount() async throws {
        try await isolated {
            let keypair = try newKeypair()
            _ = try AccountSignIn.watchOnly(pubkey: keypair.pubkey, acceptance: acceptance)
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
            let keypair = try AccountSignIn.watchOnly(pubkey: pubkey, acceptance: acceptance)

            #expect(keypair == Keypair(privkey: "", pubkey: pubkey))
            #expect(NostrKey.load() == keypair)
            #expect(NostrKey.isWatchOnly(pubkey: pubkey))
            #expect(AccountSignIn.message(for: keypair) == nil)
        }
    }

    @Test func newRemoteSigner_works_alsoAfterBrowsingTheNpub() async throws {
        try await isolated {
            let pubkey = try newKeypair().pubkey
            _ = try AccountSignIn.watchOnly(pubkey: pubkey, acceptance: acceptance)
            connectSigner(for: pubkey)
            let keypair = try await AccountSignIn.remote(pubkey: pubkey, acceptance: acceptance)

            #expect(keypair.isRemote)
            #expect(NostrKey.load() == keypair)
            #expect(!NostrKey.isWatchOnly(pubkey: pubkey))
            #expect(Nip46SessionStore.load(pubkey: pubkey) != nil)
        }
    }

    // MARK: - A signer that connects for an account whose key is here

    /// The account list, active account and message, which an unfinished sign-in leaves alone.
    private func expectNothingChanged(active: Keypair, accounts: [String]) {
        #expect(NostrKey.load() == active)
        #expect(NostrKey.accounts() == accounts)
        #expect(SuccessToast.shared.content == nil)
    }

    private func signIn(_ signer: FakeSigner, on url: String) -> Task<Keypair, Error> {
        Task { try await Nip46LoginViewModel.logIn(bunkerURI: signer.bunkerURI(relay: url), acceptance: acceptance) }
    }

    private func withSigners(_ signers: [FakeSigner], _ body: (SignerRelay, String) async throws -> Void) async throws {
        let relay = try SignerRelay(signers: signers)
        let url = await relay.start()
        SuccessToast.shared.dismiss()
        let result: Result<Void, Error>
        do { result = .success(try await body(relay, url)) } catch { result = .failure(error) }
        await Nip46Manager.shared.clearActive()
        SuccessToast.shared.dismiss()
        for signer in signers { Nip46SessionStore.delete(pubkey: signer.user.pubkey) }
        relay.stop()
        try result.get()
    }

    @Test func silentSigner_accountIsActiveOnlyOnceSignInFinishes() async throws {
        try await isolated {
            let stored = try newKeypair(), current = try newKeypair()
            NostrKey.save(stored, acceptance: acceptance)
            NostrKey.save(current, acceptance: acceptance)
            let signer = FakeSigner(user: stored, key: try newKeypair(), answersLogout: false)
            try await withSigners([signer]) { relay, url in
                let task = signIn(signer, on: url)
                try await relay.waitForLogout(from: signer)
                expectNothingChanged(active: current, accounts: [stored.pubkey, current.pubkey])

                #expect(try await task.value == stored)
                #expect(NostrKey.load() == stored)
                #expect(NostrKey.loadAccount(pubkey: stored.pubkey) == stored)
                #expect(!Nip46SessionStore.isRemoteAccount(pubkey: stored.pubkey))
                #expect(SuccessToast.shared.content?.message == "Signed in with the key already on this phone.")
            }
        }
    }

    @Test func silentSigner_cancelled_changesNothing_andEndsTheNewSession() async throws {
        try await isolated {
            let stored = try newKeypair(), current = try newKeypair()
            NostrKey.save(stored, acceptance: acceptance)
            NostrKey.save(current, acceptance: acceptance)
            let signer = FakeSigner(user: stored, key: try newKeypair(), answersLogout: false)
            try await withSigners([signer]) { relay, url in
                let task = signIn(signer, on: url)
                try await relay.waitForLogout(from: signer)
                task.cancel()

                await #expect(throws: CancellationError.self) { try await task.value }
                expectNothingChanged(active: current, accounts: [stored.pubkey, current.pubkey])
                #expect(NostrKey.loadAccount(pubkey: stored.pubkey) == stored)
                #expect(!Nip46SessionStore.isRemoteAccount(pubkey: stored.pubkey))
                #expect(Nip46Manager.shared.activeSession == nil)
            }
        }
    }

    /// The account on screen has a signer too. It signs during the wait and after the cancel.
    @Test func silentSigner_cancelled_leavesTheCurrentAccountsSignerWorking() async throws {
        try await isolated {
            let stored = try newKeypair(), current = try newKeypair()
            NostrKey.save(stored, acceptance: acceptance)
            let silent = FakeSigner(user: stored, key: try newKeypair(), answersLogout: false)
            let working = FakeSigner(user: current, key: try newKeypair(), answersLogout: true)
            try await withSigners([silent, working]) { relay, url in
                let remote = try await signIn(working, on: url).value
                #expect(remote.isRemote)
                let session = Nip46SessionStore.load(pubkey: current.pubkey)

                let task = signIn(silent, on: url)
                try await relay.waitForLogout(from: silent)
                let during = try await Signer.sign(keypair: remote, kind: 1, tags: [], content: "during")
                #expect(during.pubkey == current.pubkey)
                task.cancel()
                await #expect(throws: CancellationError.self) { try await task.value }

                expectNothingChanged(active: remote, accounts: [stored.pubkey, current.pubkey])
                #expect(Nip46SessionStore.load(pubkey: current.pubkey) == session)
                #expect(!Nip46SessionStore.isRemoteAccount(pubkey: stored.pubkey))
                // The client that signed during the wait is still the one in use.
                #expect(Nip46Manager.shared.activeSession == session)
                let after = try await Signer.sign(keypair: remote, kind: 1, tags: [], content: "after")
                #expect(after.pubkey == current.pubkey)
                #expect(!relay.loggedOut(working))
            }
        }
    }

    /// Cancelled before the account is saved, with no key here and an earlier signer to keep.
    @Test func cancelledReconnect_keepsTheEarlierSession() async throws {
        try await isolated {
            let account = try newKeypair(), current = try newKeypair()
            NostrKey.save(Keypair(privkey: "", pubkey: account.pubkey), acceptance: acceptance)
            connectSigner(for: account.pubkey)
            let earlier = Nip46SessionStore.load(pubkey: account.pubkey)
            NostrKey.save(current, acceptance: acceptance)
            let signer = FakeSigner(user: account, key: try newKeypair(), answersLogout: true)
            try await withSigners([signer]) { relay, url in
                let task = signIn(signer, on: url)
                task.cancel()

                await #expect(throws: CancellationError.self) { try await task.value }
                expectNothingChanged(active: current, accounts: [account.pubkey, current.pubkey])
                #expect(Nip46SessionStore.load(pubkey: account.pubkey) == earlier)
                #expect(relay.loggedOut(signer))
            }
        }
    }

    // MARK: - A key that can't be read

    private static let unreadable =
        "We couldn\u{2019}t check the keys on this phone, so nothing was changed. Unlock your phone and try again."

    @Test func onlyAMissingItemCountsAsNoKey() throws {
        let keypair = try newKeypair()
        let data = Data("\(keypair.privkey):\(keypair.pubkey)".utf8)
        #expect(try NostrKey.keypair(status: errSecItemNotFound, data: nil) == nil)
        #expect(try NostrKey.keypair(status: errSecSuccess, data: data) == keypair)
        for status in [errSecInteractionNotAllowed, errSecAuthFailed, errSecNotAvailable] {
            #expect(throws: NostrKey.KeyUnreadable()) { try NostrKey.keypair(status: status, data: nil) }
        }
        #expect(throws: NostrKey.KeyUnreadable()) { try NostrKey.keypair(status: errSecSuccess, data: nil) }
    }

    private func item(_ pubkey: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: "com.wisp.nostr",
         kSecAttrAccount as String: "account_\(pubkey)"]
    }

    private func storedData(_ pubkey: String) -> Data? {
        var result: AnyObject?
        SecItemCopyMatching(item(pubkey).merging([kSecReturnData as String: true]) { $1 } as CFDictionary, &result)
        return result as? Data
    }

    /// A test can't lock the phone, so the stored item is one the app can't make sense of.
    @Test func unreadableKey_stopsNpubAndSignerSignIns_andChangesNothing() async throws {
        try await isolated {
            let account = try newKeypair(), current = try newKeypair()
            let damaged = Data("damaged".utf8)
            listWithoutKey(account.pubkey)
            SecItemDelete(item(account.pubkey) as CFDictionary)
            let added = SecItemAdd(item(account.pubkey).merging([kSecValueData as String: damaged]) { $1 } as CFDictionary, nil)
            #expect(added == errSecSuccess)
            UserDefaults.standard.set(true, forKey: "watch_only_\(account.pubkey)")
            defer { UserDefaults.standard.removeObject(forKey: "watch_only_\(account.pubkey)") }
            NostrKey.save(current, acceptance: acceptance)
            let signer = FakeSigner(user: account, key: try newKeypair(), answersLogout: true)

            @MainActor func expectUntouched() {
                expectNothingChanged(active: current, accounts: [account.pubkey, current.pubkey])
                #expect(storedData(account.pubkey) == damaged)
                #expect(NostrKey.isWatchOnly(pubkey: account.pubkey))
                #expect(TermsAcceptance.load(pubkey: account.pubkey) == nil)
                #expect(!Nip46SessionStore.isRemoteAccount(pubkey: account.pubkey))
            }
            try await withSigners([signer]) { relay, url in
                let npub = #expect(throws: NostrKey.KeyUnreadable.self) {
                    try AccountSignIn.watchOnly(pubkey: account.pubkey, acceptance: acceptance)
                }
                #expect(npub?.localizedDescription == Self.unreadable)
                expectUntouched()

                let remote = await #expect(throws: NostrKey.KeyUnreadable.self) { try await signIn(signer, on: url).value }
                #expect(remote.map(Nip46LoginViewModel.message(for:)) == Self.unreadable)
                expectUntouched()
                #expect(relay.loggedOut(signer))
                #expect(Nip46Manager.shared.activeSession == nil)
            }
        }
    }
}

/// A signer app for `user`, reached at its own `key`.
private nonisolated struct FakeSigner: Sendable {
    let user: Keypair
    let key: Keypair
    let answersLogout: Bool

    func bunkerURI(relay: String) -> String {
        Nip46.buildBunkerURI(signerPubkey: key.pubkey, relays: [relay])
    }

    /// The reply to a request, or nil to stay silent.
    func reply(to method: String, params: [String]) -> Any? {
        switch method {
        case Nip46.Method.connect: return "ack"
        case Nip46.Method.getPublicKey: return user.pubkey
        case Nip46.Method.signEvent:
            guard let template = params.first.flatMap({ try? JSONSerialization.jsonObject(with: Data($0.utf8)) }) as? [String: Any],
                  let privkey = Hex.decode(user.privkey) else { return nil }
            return try? NostrEvent.sign(
                privkey32: privkey, pubkey: user.pubkey, kind: template["kind"] as? Int ?? -1,
                createdAt: template["created_at"] as? Int ?? 0, tags: template["tags"] as? [[String]] ?? [],
                content: template["content"] as? String ?? ""
            ).toJSON()
        case Nip46.Method.logout: return answersLogout ? "ack" : nil
        default: return NSNull()
        }
    }
}

/// A relay on this computer with the signers behind it.
private nonisolated final class SignerRelay: @unchecked Sendable {
    struct NoLogout: Error {}

    private let signers: [FakeSigner]
    private let listener: NWListener
    private let queue = DispatchQueue(label: "signer-relay")
    private var connections: [NWConnection] = []
    private var subscriptions: [(id: String, app: String, connection: NWConnection)] = []
    private var logouts: Set<String> = []

    init(signers: [FakeSigner]) throws {
        self.signers = signers
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        parameters.defaultProtocolStack.applicationProtocols.insert(NWProtocolWebSocket.Options(), at: 0)
        listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [self] connection in
            connections.append(connection)
            connection.start(queue: queue)
            receive(on: connection)
        }
    }

    func start() async -> String {
        await withCheckedContinuation { done in
            listener.stateUpdateHandler = { [listener] state in
                if case .ready = state {
                    listener.stateUpdateHandler = nil
                    done.resume(returning: "ws://127.0.0.1:\(listener.port!.rawValue)")
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        queue.async { [self] in
            listener.cancel()
            connections.forEach { $0.cancel() }
        }
    }

    func loggedOut(_ signer: FakeSigner) -> Bool { queue.sync { logouts.contains(signer.key.pubkey) } }

    func waitForLogout(from signer: FakeSigner) async throws {
        for _ in 0..<1000 {
            if loggedOut(signer) { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NoLogout()
    }

    private func receive(on connection: NWConnection) {
        connection.receiveMessage { [self] data, _, _, error in
            guard error == nil, let data else { return }
            if let frame = try? JSONSerialization.jsonObject(with: data) as? [Any] { handle(frame, on: connection) }
            receive(on: connection)
        }
    }

    private func handle(_ frame: [Any], on connection: NWConnection) {
        if frame.first as? String == "REQ", frame.count >= 3, let id = frame[1] as? String {
            if let app = ((frame[2] as? [String: Any])?["#p"] as? [String])?.first {
                subscriptions.append((id, app, connection))
            }
            send("[\"EOSE\",\"\(id)\"]", on: connection)
        } else if frame.first as? String == "EVENT", frame.count >= 2,
                  let json = frame[1] as? [String: Any], let event = NostrEvent(json: json) {
            send("[\"OK\",\"\(event.id)\",true,\"\"]", on: connection)
            try? answer(event)
        }
    }

    private func answer(_ event: NostrEvent) throws {
        guard let signer = signers.first(where: { event.tags.contains(["p", $0.key.pubkey]) }),
              let privkey = Hex.decode(signer.key.privkey) else { return }
        let text = try Nip46.decryptFromSigner(payload: event.content, appPriv32: privkey, signerPubkeyHex: event.pubkey)
        guard let request = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any],
              let id = request["id"] as? String, let method = request["method"] as? String else { return }
        if method == Nip46.Method.logout { logouts.insert(signer.key.pubkey) }
        guard let result = signer.reply(to: method, params: request["params"] as? [String] ?? []) else { return }
        let response = try JSONSerialization.data(withJSONObject: ["id": id, "result": result])
        let reply = try NostrEvent.sign(
            privkey32: privkey, pubkey: signer.key.pubkey, kind: Nip46.kind,
            createdAt: Int(Date().timeIntervalSince1970), tags: [["p", event.pubkey]],
            content: try Nip46.encryptToSigner(
                plaintext: String(decoding: response, as: UTF8.self), appPriv32: privkey, signerPubkeyHex: event.pubkey
            )
        )
        for subscription in subscriptions where subscription.app == event.pubkey {
            send("[\"EVENT\",\"\(subscription.id)\",\(reply.toJSON())]", on: subscription.connection)
        }
    }

    private func send(_ text: String, on connection: NWConnection) {
        let context = NWConnection.ContentContext(
            identifier: "text", metadata: [NWProtocolWebSocket.Metadata(opcode: .text)]
        )
        connection.send(content: Data(text.utf8), contentContext: context, completion: .idempotent)
    }
}
