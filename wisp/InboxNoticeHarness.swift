#if DEBUG
import SwiftUI

/// Debug-only host for the inbox card on Messages, reached with `-InboxNoticeHarness <scenario>`.
/// No login and no network: the relays are made up here. The list and the mover are the real ones.
struct InboxNoticeHarness: View {
    enum Scenario: String {
        /// The closed inbox is the only one, with a signer app.
        case only
        /// They also have another inbox.
        case others
        /// Our relay doesn't answer.
        case failed
    }

    private static let keypair: Keypair = {
        let key = Data(repeating: 1, count: 32)
        return Keypair(privkey: Hex.encode(key), pubkey: (try? Schnorr.xonlyPubkey(privkey32: key)).map(Hex.encode) ?? "")
    }()

    @State private var messages = MessagesViewModel(keypair: Self.keypair, repo: DmRepository())
    @State private var mover: InboxMover
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init(scenario: Scenario) { _mover = State(initialValue: InboxMover(env: Self.environment(scenario))) }

    private static func environment(_ scenario: Scenario) -> InboxMover.Environment {
        let inboxes = [RelayDefaults.closedInbox] + (scenario == .others ? ["wss://inbox.example.com"] : [])
        var tests: [NostrEvent] = []
        return InboxMover.Environment(
            isActive: { _ in true },
            canSign: { _ in true },
            isRemote: { _ in true },
            localList: { _ in (inboxes.map { ["relay", $0] }, 1) },
            emptiedBefore: { _ in false },
            writeRelays: { _ in .noList },
            listRelays: { _ in [] },
            reader: RelayReader(transport: RelayReadTransport(
                subscribe: { _, relays, _, sink in relays.forEach(sink.onEose) },
                connected: { _ in Set(RelayDefaults.defaults) },
                unsubscribe: { _ in }
            )),
            sign: { try await Signer.sign(keypair: $0, kind: Nip51Lists.kindDmRelays, tags: $1, content: $2, createdAt: $3) },
            publish: { event, relays, _ in
                try? await Task.sleep(for: .seconds(1))
                tests.append(event)
                return scenario == .failed ? [] : relays
            },
            fetch: { _, _ in tests },
            adopt: { _ in },
            useHere: { _, _ in },
            now: { NostrClock.now() },
            retries: []
        )
    }

    var body: some View {
        let settings = AppSettings.shared
        let resolved = settings.resolveTheme(systemColorScheme: systemColorScheme, contrast: contrast)
        ResolvedThemeProxy.update(resolved)
        return DmListView(viewModel: messages, inboxMover: mover, onTap: { _ in }, onCompose: {})
            .background(Color.wispBackground)
            .environment(settings)
            .environment(\.theme, resolved)
            .preferredColorScheme(settings.preferredColorScheme)
            .task { await mover.check(Self.keypair) }
    }
}
#endif
