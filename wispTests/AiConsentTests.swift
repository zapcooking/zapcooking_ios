import Foundation
import Testing
@testable import wisp

extension AiConsentStore {
    /// A store that already holds consent (version 0 is always met) in a
    /// throwaway suite: for tests that exercise sending, not consent.
    static var alreadyAllowed: AiConsentStore {
        AiConsentStore(defaults: UserDefaults(suiteName: "AiConsent-allowed-\(UUID().uuidString)") ?? .standard, version: 0)
    }
}

/// AI data-sharing consent (Guideline 5.1.2(i)). Nothing reaches an AI
/// endpoint until the member taps Allow; a verified non-member never sees
/// the prompt. Every request here is a counting fake; nothing touches the
/// network.
@MainActor
struct AiConsentTests {

    // MARK: Fixtures

    private static func store(version: Int = AiConsent.currentVersion) throws -> AiConsentStore {
        let defaults = try #require(UserDefaults(suiteName: "AiConsentTests-\(UUID().uuidString)"))
        return AiConsentStore(defaults: defaults, version: version)
    }

    private static func keypair(_ fill: Character = "7") -> Keypair {
        Keypair(privkey: String(repeating: "1", count: 64), pubkey: String(repeating: fill, count: 64))
    }

    private static let member = MembershipStatus(found: true, isActive: true, owner: true)
    private static let nonMember = MembershipStatus(found: true, isActive: false, owner: true)

    private static let parent = NostrEvent(
        id: String(repeating: "ab", count: 32),
        pubkey: String(repeating: "cd", count: 32),
        kind: 1, createdAt: 1_700_000_000, tags: [], content: "made this https://example.com/dish.jpg",
        sig: String(repeating: "0", count: 128)
    )

    private final class Counter { var count = 0 }

    private func waitFor(_ condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    // MARK: Storage

    @Test func store_isPerPubkey_versioned_andWithdrawable() throws {
        let store = try Self.store()
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "b", count: 64)
        #expect(!store.isGranted(pubkey: a))
        store.grant(pubkey: a)
        #expect(store.isGranted(pubkey: a))
        #expect(!store.isGranted(pubkey: b), "consent is per account")
        #expect(store.defaults.integer(forKey: "ai_consent_version_\(a)") == AiConsent.currentVersion)

        var bumped = store
        bumped.version = AiConsent.currentVersion + 1
        #expect(!bumped.isGranted(pubkey: a), "a version bump asks again")
        #expect(bumped.hasStoredConsent(pubkey: a), "the old consent stays withdrawable")

        store.withdraw(pubkey: a)
        #expect(!store.isGranted(pubkey: a))
        #expect(!store.hasStoredConsent(pubkey: a))
    }

    /// The key ends in `_<pubkey>`, so account deletion's suffix sweep
    /// removes it with the rest of the account.
    @Test func store_keyIsSweptByAccountDeletion() throws {
        let store = try Self.store()
        let pk = String(repeating: "c", count: 64)
        store.grant(pubkey: pk)
        AccountDeletion.sweepDefaults(pubkey: pk, defaults: store.defaults)
        #expect(!store.hasStoredConsent(pubkey: pk))
    }

    @Test func copy_namesOpenAIThePublicKeyAndPolicy() {
        #expect(AiConsent.title == "Cheffy uses AI")
        #expect(AiConsent.body.contains("OpenAI"))
        #expect(AiConsent.body.contains("public key"))
        #expect(AiConsent.body.contains("Nothing is sent unless you allow it."))
        #expect(AiConsent.privacyPolicyURL.absoluteString == "https://zap.cooking/privacy")
        #expect(AiConsent.allowTitle == "Allow" && AiConsent.declineTitle == "Not now")
    }

    // MARK: Preflight

    @Test func preflight_onlyAVerifiedNonMemberSkipsTheAsk() {
        #expect(AiConsent.preflight(forMembership: Self.nonMember) == .notMember)
        #expect(AiConsent.preflight(forMembership: MembershipStatus(found: false, isActive: false, owner: true)) == .notMember)
        #expect(AiConsent.preflight(forMembership: Self.member) == .ask)
        #expect(AiConsent.preflight(forMembership: MembershipStatus(found: true, isActive: false, owner: false)) == .ask,
                "an unverified answer is not a denial")
        #expect(AiConsent.preflight(forMembership: nil) == .ask, "a failed check asks")
    }

    @Test func preflight_storedConsentSendsWithoutTheOwnerCheck() async throws {
        let store = try Self.store()
        let pk = String(repeating: "d", count: 64)
        store.grant(pubkey: pk)
        let decision = await store.preflight(pubkey: pk) {
            Issue.record("no owner check once consent is stored")
            return Self.member
        }
        #expect(decision == .send)
    }

    // MARK: Cheffy

    @Test func cheffy_noRequestWithoutConsent_allowSends_secondSendDoesNotAsk() async throws {
        let store = try Self.store()
        let sent = Counter()
        let vm = CheffyViewModel(
            sendTurn: { _, _ in sent.count += 1; return "Sure." },
            readMembership: { _ in Self.member },
            consent: store
        )
        let keypair = Self.keypair()
        await vm.checkGate(keypair: keypair)

        #expect(vm.send("Can I use yogurt?", mode: .chat, keypair: keypair) == false)
        #expect(vm.consentRequest == .send("Can I use yogurt?", .chat))
        #expect(vm.thread.isEmpty, "nothing shown or sent before Allow")
        #expect(!vm.loading)
        try await Task.sleep(for: .milliseconds(30))
        #expect(sent.count == 0)

        #expect(vm.allowConsent(keypair: keypair) == .send("Can I use yogurt?", .chat))
        #expect(vm.consentRequest == nil)
        #expect(store.isGranted(pubkey: keypair.pubkey))
        await waitFor { !vm.loading }
        #expect(sent.count == 1)
        let first = try #require(vm.thread.first)
        #expect(first.content == "Can I use yogurt?")

        #expect(vm.send("And for sour cream?", mode: .chat, keypair: keypair))
        #expect(vm.consentRequest == nil)
        await waitFor { !vm.loading }
        #expect(sent.count == 2)
    }

    @Test func cheffy_notNowSendsNothing_andAsksAgainNextTime() async throws {
        let store = try Self.store()
        let sent = Counter()
        let vm = CheffyViewModel(
            sendTurn: { _, _ in sent.count += 1; return "Sure." },
            readMembership: { _ in Self.member },
            consent: store
        )
        let keypair = Self.keypair()
        await vm.checkGate(keypair: keypair)

        vm.send("", mode: .hungry, keypair: keypair)
        #expect(vm.consentRequest == .send("", .hungry), "Surprise me asks too")
        vm.declineConsent()
        #expect(vm.consentRequest == nil)
        #expect(vm.thread.isEmpty)
        #expect(!store.isGranted(pubkey: keypair.pubkey))

        vm.send("hello", mode: .chat, keypair: keypair)
        #expect(vm.consentRequest == .send("hello", .chat), "asks again")
        try await Task.sleep(for: .milliseconds(30))
        #expect(sent.count == 0)
    }

    @Test func cheffy_withdrawingAsksAgain_includingOnRetry() async throws {
        let store = try Self.store()
        let sent = Counter()
        let vm = CheffyViewModel(
            sendTurn: { _, _ in sent.count += 1; throw ZapCookingApiError.transport("offline") },
            readMembership: { _ in Self.member },
            consent: store
        )
        let keypair = Self.keypair()
        store.grant(pubkey: keypair.pubkey)
        await vm.checkGate(keypair: keypair)
        vm.send("a", mode: .chat, keypair: keypair)
        await waitFor { !vm.loading }
        #expect(sent.count == 1)

        // Settings → Account → Privacy → Withdraw.
        store.withdraw(pubkey: keypair.pubkey)
        vm.retry(keypair: keypair)
        #expect(vm.consentRequest == .retry)
        #expect(vm.send("b", mode: .chat, keypair: keypair) == false)
        try await Task.sleep(for: .milliseconds(30))
        #expect(sent.count == 1, "nothing sent after withdrawal")
    }

    @Test func cheffy_nonMemberNeverSeesTheSheet() async throws {
        let vm = CheffyViewModel(
            sendTurn: { _, _ in Issue.record("must not send"); return "" },
            readMembership: { _ in Self.nonMember },
            consent: try Self.store()
        )
        let keypair = Self.keypair()
        await vm.checkGate(keypair: keypair)
        #expect(vm.gate == .notMember)
        #expect(vm.send("hi", mode: .chat, keypair: keypair) == false)
        #expect(vm.consentRequest == nil)
    }

    // MARK: Note Review (option a: owner check first)

    @Test func noteReview_nonMemberGetsMembersOnly_noSheet_noRequest() async throws {
        let sent = Counter()
        let vm = NoteReviewViewModel(
            draftRequest: { _, _ in sent.count += 1; return .success(output: "x") },
            readMembership: { _ in Self.nonMember },
            consent: try Self.store()
        )
        vm.open(parent: Self.parent, imageUrls: ["https://example.com/dish.jpg"])
        vm.choose(.comment, keypair: Self.keypair())
        await waitFor { vm.phase == .membersOnly }
        #expect(vm.phase == .membersOnly)
        #expect(vm.consentStep == nil)
        #expect(sent.count == 0)
    }

    @Test func noteReview_memberIsAsked_allowSends_andStores() async throws {
        let store = try Self.store()
        let sent = Counter()
        let vm = NoteReviewViewModel(
            draftRequest: { _, _ in sent.count += 1; return .success(output: "Lovely crust!") },
            readMembership: { _ in Self.member },
            consent: store
        )
        let keypair = Self.keypair()
        vm.open(parent: Self.parent, imageUrls: ["https://example.com/dish.jpg"])
        vm.choose(.comment, keypair: keypair)
        await waitFor { vm.consentStep == .asking }
        #expect(vm.consentStep == .asking)
        #expect(vm.phase == .choose)
        #expect(sent.count == 0)

        vm.allowConsent(keypair: keypair)
        #expect(vm.consentStep == nil)
        #expect(store.isGranted(pubkey: keypair.pubkey))
        await waitFor { vm.phase == .draft }
        #expect(vm.draft == "Lovely crust!")
        #expect(sent.count == 1)
    }

    @Test func noteReview_notNowReturnsToChoose_andAsksAgain() async throws {
        let store = try Self.store()
        let sent = Counter()
        let checks = Counter()
        let vm = NoteReviewViewModel(
            draftRequest: { _, _ in sent.count += 1; return .success(output: "x") },
            readMembership: { _ in checks.count += 1; return Self.member },
            consent: store
        )
        let keypair = Self.keypair()
        vm.open(parent: Self.parent, imageUrls: ["https://example.com/dish.jpg"])
        vm.choose(.recipe, keypair: keypair)
        await waitFor { vm.consentStep == .asking }
        vm.declineConsent()
        #expect(vm.consentStep == nil)
        #expect(vm.phase == .choose)
        #expect(!store.isGranted(pubkey: keypair.pubkey))

        vm.choose(.recipe, keypair: keypair)
        await waitFor { vm.consentStep == .asking }
        #expect(vm.consentStep == .asking)
        #expect(checks.count == 2)
        #expect(sent.count == 0)
    }

    @Test func noteReview_failedOwnerCheckAsks() async throws {
        let vm = NoteReviewViewModel(
            draftRequest: { _, _ in Issue.record("must not send"); return .success(output: "x") },
            readMembership: { _ in throw ZapCookingApiError.transport("offline") },
            consent: try Self.store()
        )
        vm.open(parent: Self.parent, imageUrls: ["https://example.com/dish.jpg"])
        vm.choose(.comment, keypair: Self.keypair())
        await waitFor { vm.consentStep == .asking }
        #expect(vm.consentStep == .asking)
    }

    @Test func noteReview_storedConsentSkipsCheckAndPrompt() async throws {
        let store = try Self.store()
        let keypair = Self.keypair()
        store.grant(pubkey: keypair.pubkey)
        let sent = Counter()
        let vm = NoteReviewViewModel(
            draftRequest: { _, _ in sent.count += 1; return .success(output: "x") },
            readMembership: { _ in Issue.record("no owner check once allowed"); return Self.member },
            consent: store
        )
        vm.open(parent: Self.parent, imageUrls: ["https://example.com/dish.jpg"])
        vm.choose(.comment, keypair: keypair)
        #expect(vm.consentStep == nil)
        await waitFor { vm.phase == .draft }
        #expect(sent.count == 1)
    }

    // MARK: AI alt text (option a: owner check first)

    @Test func altText_nonMemberGetsNotMember_withNothingSent() async throws {
        let generated = Counter()
        let outcome = await AltTextGenerator.generateWithConsent(
            keypair: Self.keypair(),
            consent: try Self.store(),
            readMembership: { _ in Self.nonMember },
            generate: { generated.count += 1; return .success("x") }
        )
        #expect(outcome == .result(.notMember))
        #expect(generated.count == 0)
    }

    @Test func altText_memberWithoutConsentIsAsked_withNothingSent() async throws {
        let generated = Counter()
        let outcome = await AltTextGenerator.generateWithConsent(
            keypair: Self.keypair(),
            consent: try Self.store(),
            readMembership: { _ in Self.member },
            generate: { generated.count += 1; return .success("x") }
        )
        #expect(outcome == .needsConsent)
        #expect(generated.count == 0)
    }

    @Test func altText_afterAllowGenerates() async throws {
        let store = try Self.store()
        let keypair = Self.keypair()
        store.grant(pubkey: keypair.pubkey)
        let generated = Counter()
        let outcome = await AltTextGenerator.generateWithConsent(
            keypair: keypair,
            consent: store,
            readMembership: { _ in Issue.record("no owner check once allowed"); return Self.member },
            generate: { generated.count += 1; return .success("A bowl of ramen.") }
        )
        #expect(outcome == .result(.success("A bowl of ramen.")))
        #expect(generated.count == 1)
    }

    @Test func altText_noKeypairIsNotSignedIn() async throws {
        let outcome = await AltTextGenerator.generateWithConsent(
            keypair: nil,
            consent: try Self.store(),
            readMembership: { _ in Self.member },
            generate: { Issue.record("must not send"); return .success("x") }
        )
        #expect(outcome == .result(.notSignedIn))
    }

    // MARK: Settings

    @Test func privacyCard_onUSStorefrontOrWhenConsentIsStored() {
        #expect(AccountSettingsView.privacyCardVisible(isUSStorefront: true, hasStoredConsent: false))
        #expect(AccountSettingsView.privacyCardVisible(isUSStorefront: false, hasStoredConsent: true))
        #expect(AccountSettingsView.privacyCardVisible(isUSStorefront: true, hasStoredConsent: true))
        #expect(!AccountSettingsView.privacyCardVisible(isUSStorefront: false, hasStoredConsent: false))
    }
}
