#if DEBUG
import Security
import SwiftUI

/// The real Spark setup screen for a made-up account whose stored recovery phrase can't be read,
/// so nothing can be set up (`-WalletPhraseHarness`). No wallet connects.
struct WalletPhraseHarness: View {
    @State private var settings = AppSettings.shared
    @State private var store: WalletStore

    init() {
        let priv = Schnorr.randomPrivkey()
        let pub = Hex.encode((try? Schnorr.xonlyPubkey(privkey32: priv)) ?? Data(count: 32))
        SecItemAdd([
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "com.wisp.nostr",
            kSecAttrAccount as String: "spark_seed_\(pub)",
            kSecValueData as String: Data([0xff, 0xfe, 0xff]),
        ] as CFDictionary, nil)
        _store = State(initialValue: WalletStore(keypair: Keypair(privkey: Hex.encode(priv), pubkey: pub)))
    }

    var body: some View {
        NavigationStack { SparkSetupView(store: store, dismiss: {}) }
            .preferredColorScheme(settings.preferredColorScheme)
            .onDisappear { WalletKeychain.deleteSparkMnemonic(for: store.keypair.pubkey) }
    }
}
#endif
