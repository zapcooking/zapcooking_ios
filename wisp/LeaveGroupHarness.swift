#if DEBUG
import SwiftUI

/// Room info for a made-up group on a relay that can't be reached (`-LeaveGroupHarness`): nothing
/// listens on port 1 of this machine. The group list that would be published is dropped.
struct LeaveGroupHarness: View {
    private static let relay = "ws://127.0.0.1:1"
    private static let group = "made-up-group"

    @State private var listVM: GroupListViewModel
    @State private var redraws = 0
    private let pool: GroupRelayPool
    private let keypair: Keypair
    @State private var isOpen = true
    @State private var isSetUp = false
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init() {
        let priv = Data(repeating: 7, count: 32)
        let pub = Hex.encode((try? Schnorr.xonlyPubkey(privkey32: priv)) ?? Data(count: 32))
        keypair = Keypair(privkey: Hex.encode(priv), pubkey: pub)
        pool = GroupRelayPool()
        _listVM = State(initialValue: GroupListViewModel(keypair: keypair, pool: pool, sendList: { _, _ in }))
    }

    var body: some View {
        let settings = AppSettings.shared
        let resolved = settings.resolveTheme(systemColorScheme: systemColorScheme, contrast: contrast)
        ResolvedThemeProxy.update(resolved)
        return NavigationStack {
            VStack {
                if listVM.repository.joinedGroups.isEmpty { Text("Removed") } else { Button("Open Room info") { isOpen = true } }
            }
            .navigationDestination(isPresented: $isOpen) {
                // A new model on every redraw, as in `MessagesView`.
                let _ = redraws
                GroupDetailView(viewModel: GroupRoomViewModel(keypair: keypair, relayUrl: Self.relay, groupId: Self.group,
                                                              repository: listVM.repository, pool: pool))
            }
        }
        .environment(settings)
        .environment(\.theme, resolved)
        .preferredColorScheme(settings.preferredColorScheme)
        .task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                redraws += 1
            }
        }
        .onAppear {
            guard !isSetUp else { return }
            isSetUp = true
            listVM.repository.addGroup(relayUrl: Self.relay, groupId: Self.group, name: "Sunday Bakers")
            GroupListViewModelRegistry.register(listVM)
        }
    }
}
#endif
