#if DEBUG
import Security
import SwiftUI

/// The real drawer for a made-up account with one saved message (and a stored
/// phrase, for `wallet`), for the logout question
/// (`-LogoutQuestionHarness key|wallet|signer`). Logging out here only removes what this added.
struct LogoutQuestionHarness: View {
    enum Scenario: String { case key, wallet, signer }

    let scenario: Scenario
    private let keypair: Keypair
    @State private var store: WalletStore
    @State private var ready = false
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(scenario: Scenario) {
        self.scenario = scenario
        let priv = Data(repeating: 7, count: 32)
        let pub = Hex.encode((try? Schnorr.xonlyPubkey(privkey32: priv)) ?? Data(count: 32))
        keypair = Keypair(privkey: scenario == .signer ? "" : Hex.encode(priv), pubkey: pub)
        _store = State(initialValue: WalletStore(keypair: keypair))
        if scenario == .wallet {
            SecItemAdd([
                kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.wisp.nostr",
                kSecAttrAccount as String: "spark_seed_\(pub)",
                kSecValueData as String: Data("made up".utf8),
            ] as CFDictionary, nil)
        }
        if scenario == .signer {
            Nip46SessionStore.save(Nip46Session(
                userPubkey: pub, appPrivkeyHex: Hex.encode(priv), appPubkey: pub, signerPubkey: pub,
                relays: [], bunkerURI: "bunker://made-up", createdAt: 1
            ))
        }
    }

    var body: some View {
        let settings = AppSettings.shared
        let resolved = settings.resolveTheme(systemColorScheme: systemColorScheme, contrast: contrast)
        ResolvedThemeProxy.update(resolved)
        return Group {
            if ready {
                SidebarDrawerView(profile: nil, keypair: keypair, onClose: {}, onSelectTab: { _ in },
                                  onLogout: { Task { await cleanUp() } })
            } else {
                Text("Removed")
            }
        }
        .environment(settings)
        .environment(store)
        .environment(\.theme, resolved)
        .preferredColorScheme(settings.preferredColorScheme)
        .task {
            await DmStore.shared.enqueue(ownerPubkey: keypair.pubkey, conversationKey: "c", msg: DmMessage(
                id: "w:1", senderPubkey: "s", content: "made up", createdAt: 1, giftWrapId: "w",
                rumorId: "r", replyToId: nil, participants: ["s"]
            ))
            ready = true
        }
    }

    private func cleanUp() async {
        await DmStore.shared.deleteAllForOwner(keypair.pubkey)
        if scenario == .wallet { WalletKeychain.deleteSparkMnemonic(for: keypair.pubkey) }
        if scenario == .signer { Nip46SessionStore.delete(pubkey: keypair.pubkey) }
        ready = false
    }
}
#endif
