#if DEBUG
import SwiftUI

/// Debug-only host for a people list whose private part the app can't read, reached with
/// `-ListRefusalHarness`. The screen and the list code are the real ones. No login and no
/// network: the only "relay" is made up here.
struct ListRefusalHarness: View {
    private static let keypair: Keypair = {
        let key = Data(repeating: 1, count: 32)
        return Keypair(privkey: Hex.encode(key), pubkey: (try? Schnorr.xonlyPubkey(privkey32: key)).map(Hex.encode) ?? "")
    }()

    @State private var repo = PeopleListRepository(relays: ListRelays(
        fetch: { _, _, waitForAll in
            let list = try? await Signer.sign(
                keypair: Self.keypair, kind: Nip51UserLists.kindPeopleList,
                tags: [["d", "soup-cooks"], ["title", "Soup cooks"], ["p", String(repeating: "a1", count: 32)]],
                content: "text the app can't read", createdAt: 1_700_000_000
            )
            return (list.map { [$0] } ?? [], waitForAll, true)
        },
        publish: { _, _ in true }
    ))
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    var body: some View {
        let settings = AppSettings.shared
        let resolved = settings.resolveTheme(systemColorScheme: systemColorScheme, contrast: contrast)
        ResolvedThemeProxy.update(resolved)
        return NavigationStack {
            PeopleListEditorView(keypair: Self.keypair, dTag: "soup-cooks", repo: repo)
        }
        .environment(settings)
        .environment(\.theme, resolved)
        .preferredColorScheme(settings.preferredColorScheme)
        .task { await repo.bootstrap(keypair: Self.keypair) }
    }
}
#endif
