#if DEBUG
import SwiftUI

/// Chat room changes against a relay inside the app (`-RoomChangesHarness`). `-RoomChangesAnswers`
/// lists its answers to the changes in order, "yes", "no" or "none"; the last one repeats.
/// Nothing goes online, and the group list that would be published is dropped.
struct RoomChangesHarness: View {
    private static let relay = "wss://made-up.relay.test"
    private static let group = "made-up-group"
    private static let secondGroup = "second-group"

    @State private var listVM: GroupListViewModel
    @State private var redraws = 0
    @State private var path: [GroupRoom] = []
    @State private var showsInfo = false
    @State private var showsCreate = false
    @State private var showsJoin = false
    @State private var isSetUp = false
    @State private var joinProblem: RoomNotice?
    private let pool: GroupRelayPool
    private let keypair: Keypair
    @Environment(\.colorScheme) private var systemColorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    init() {
        let priv = Data(repeating: 7, count: 32)
        let pub = Hex.encode((try? Schnorr.xonlyPubkey(privkey32: priv)) ?? Data(count: 32))
        keypair = Keypair(privkey: Hex.encode(priv), pubkey: pub)
        let answers = UserDefaults.standard.string(forKey: "RoomChangesAnswers") ?? "none"
        pool = GroupRelayPool(transport: Relay(answers: answers.split(separator: ",").map(String.init)))
        _listVM = State(initialValue: GroupListViewModel(keypair: keypair, pool: pool, answerTimeout: 1, sendList: { _, _ in }))
    }

    var body: some View {
        let settings = AppSettings.shared
        let resolved = settings.resolveTheme(systemColorScheme: systemColorScheme, contrast: contrast)
        ResolvedThemeProxy.update(resolved)
        return NavigationStack(path: $path) {
            VStack(spacing: 24) {
                Button("Open the room") { open(Self.group) }
                Button("Open Room info") { showsInfo = true }
                Button("Open New room") { showsCreate = true }
                Button("Open Join room") { showsJoin = true }
                Button("Tap a room link") { Task { await tapLink() } }
                Text("Rooms: \(listVM.repository.joinedGroups.count)")
            }
            .navigationDestination(for: GroupRoom.self) { room in
                // Drawn again on every redraw, as in `MessagesView`.
                let _ = redraws
                GroupRoomDestination(keypair: keypair, room: room, repository: listVM.repository, pool: pool)
            }
            .navigationDestination(isPresented: $showsInfo) {
                // A new model on every redraw, as in `MessagesView`.
                let _ = redraws
                GroupDetailView(viewModel: GroupRoomViewModel(keypair: keypair, relayUrl: Self.relay, groupId: Self.group,
                                                              repository: listVM.repository, pool: pool))
            }
        }
        .safeAreaInset(edge: .top) {
            if !path.isEmpty {
                HStack {
                    Button("Show the second room") { open(Self.secondGroup) }
                    Text("Redraws: \(redraws)")
                }
            }
        }
        .roomNoticeAlert($joinProblem)
        .sheet(isPresented: $showsCreate) { CreateGroupSheet(viewModel: listVM) { showsCreate = false } }
        .sheet(isPresented: $showsJoin) { JoinGroupSheet(viewModel: listVM) { showsJoin = false } }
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
            for room in listVM.repository.joinedGroups { listVM.repository.removeGroup(relayUrl: room.relayUrl, groupId: room.groupId) }
            listVM.repository.addGroup(relayUrl: Self.relay, groupId: Self.group, name: "Sunday Bakers")
            listVM.repository.updateAdmins([keypair.pubkey], relayUrl: Self.relay, groupId: Self.group)
            listVM.repository.updateMembers([saveName("Ada (made up)", key: 7), saveName("Ben (made up)", key: 8)],
                                            relayUrl: Self.relay, groupId: Self.group)
            GroupListViewModelRegistry.register(listVM)
            Task { await pool.ensureRelay(Self.relay, keypair: keypair) }
        }
    }

    /// Room info looks up members without a saved name on real relays, so these get one. Returns the pubkey.
    private func saveName(_ name: String, key: UInt8) -> String {
        let priv = Data(repeating: key, count: 32)
        let pubkey = Hex.encode((try? Schnorr.xonlyPubkey(privkey32: priv)) ?? Data(count: 32))
        if let event = try? NostrEvent.sign(privkey32: priv, pubkey: pubkey, kind: 0, createdAt: NostrClock.now(),
                                            tags: [], content: "{\"name\":\"\(name)\"}") {
            _ = ProfileRepository.shared.updateFromEvent(event)
        }
        return pubkey
    }

    /// In the place of a room that is already open.
    private func open(_ group: String) {
        let ben = saveName("Ben (made up)", key: 8)
        listVM.repository.addGroup(relayUrl: Self.relay, groupId: group, name: group == Self.group ? "Sunday Bakers" : "Second Room")
        listVM.repository.addMessage(GroupMessage(id: "made-up-\(group)", senderPubkey: ben, content: "Who brings the rolls?",
                                                  createdAt: NostrClock.now(), replyToId: nil, emojiTags: [:]),
                                     relayUrl: Self.relay, groupId: group)
        if let room = listVM.repository.getRoom(relayUrl: Self.relay, groupId: group) { path = [room] }
    }

    private func tapLink() async {
        if case .failure(let error) = await listVM.joinGroup(relayUrl: Self.relay, groupId: "another-group") {
            joinProblem = GroupRoomViewModel.joinNotice(error)
        }
    }

    /// Takes the frames the app sends and answers the changes. There's no network behind it.
    nonisolated private final class Relay: GroupRelayTransport, @unchecked Sendable {
        private let lock = NSLock()
        private var answers: [String]
        init(answers: [String]) { self.answers = answers }

        func open(url: URL) -> GroupRelaySocket { Socket(relay: self) }

        func next() -> String {
            lock.withLock { answers.count > 1 ? answers.removeFirst() : answers.first ?? "none" }
        }
    }

    nonisolated private final class Socket: GroupRelaySocket, @unchecked Sendable {
        private let relay: Relay
        private let frames = AsyncStream<String>.makeStream()
        init(relay: Relay) { self.relay = relay }

        func resume() {}
        func opened() async -> Bool { true }
        func cancel() { frames.continuation.finish() }

        func receive() async throws -> String {
            for await frame in frames.stream { return frame }
            throw URLError(.networkConnectionLost)
        }

        func send(_ text: String) {
            guard let frame = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [Any], frame.count > 1 else { return }
            // It has nothing stored and says so, like a real relay. A change waits for that answer first.
            if frame[0] as? String == "REQ", let subId = frame[1] as? String {
                frames.continuation.yield("[\"EOSE\",\"\(subId)\"]")
            }
            guard frame[0] as? String == "EVENT", let id = (frame[1] as? [String: Any])?["id"] as? String else { return }
            switch relay.next() {
            case "yes": frames.continuation.yield("[\"OK\",\"\(id)\",true,\"\"]")
            case "no": frames.continuation.yield("[\"OK\",\"\(id)\",false,\"restricted: not allowed\"]")
            default: break
            }
        }
    }
}
#endif
