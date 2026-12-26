import Foundation
import Observation
import SwiftUI

@Observable
@MainActor
final class MediaServersViewModel {
    enum PublishState: Equatable {
        case idle
        case publishing
        case sent
        case failed(String)
    }

    /// Whether the person's own list is known. Until then nothing can be changed or published:
    /// that would replace a list that only couldn't be read.
    enum ListState { case reading, read, unread }

    let pubkey: String
    private(set) var servers: [String]
    private(set) var listState = ListState.reading
    var newServerInput: String = ""
    private(set) var errorMessage: String?
    private(set) var publishState: PublishState = .idle

    @ObservationIgnored private let read: (String) async -> BlossomServerList.Answer
    @ObservationIgnored private let defaults: UserDefaults
    /// The date of the list this one replaces.
    @ObservationIgnored private var replaces = 0

    init(
        pubkey: String,
        defaults: UserDefaults = .standard,
        read: @escaping (String) async -> BlossomServerList.Answer = { await BlossomServerList.read(for: $0) }
    ) {
        self.pubkey = pubkey
        self.defaults = defaults
        self.read = read
        self.servers = BlossomServerList.cached(for: pubkey, defaults: defaults)
        BlossomServerList.editorOpen = true
    }

    deinit {
        BlossomServerList.editorOpen = false
    }

    /// Call when the screen opens, and for another try.
    func load() async {
        guard listState != .read else { return }
        listState = .reading
        let answer = await read(pubkey)
        // The screen was closed. It reads again the next time.
        guard !Task.isCancelled, listState == .reading else { return }
        switch answer {
        case .list(_, createdAt: _, canReplace: false): listState = .unread
        case .list(let found, createdAt: let createdAt, canReplace: _):
            replaces = createdAt
            // Changes made here and not published yet are newer.
            if BlossomServerList.isCurrent(createdAt, for: pubkey, defaults: defaults) {
                BlossomServerList.save(servers: found, for: pubkey, createdAt: createdAt, defaults: defaults)
                servers = BlossomServerList.cached(for: pubkey, defaults: defaults)
            }
            listState = .read
        case .noList: listState = .read
        case .unread: listState = .unread
        }
    }

    func addServer() {
        guard listState == .read else { return }
        let raw = newServerInput.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingTrailingSlashes()
        guard !raw.isEmpty else { return }
        if raw.lowercased().hasPrefix("http://") {
            errorMessage = "Only HTTPS servers are supported"
            return
        }
        let url = raw.lowercased().hasPrefix("https://") ? raw : "https://\(raw)"
        if servers.contains(url) {
            errorMessage = "Server already added"
            return
        }
        servers.append(url)
        persist()
        newServerInput = ""
        errorMessage = nil
        publishState = .idle
    }

    func removeServer(at offsets: IndexSet) {
        guard listState == .read else { return }
        servers.remove(atOffsets: offsets)
        persist()
        publishState = .idle
    }

    func moveServer(from source: Int, to destination: Int) {
        guard listState == .read, servers.indices.contains(source), servers.indices.contains(destination), source != destination else { return }
        let item = servers.remove(at: source)
        servers.insert(item, at: destination)
        persist()
        publishState = .idle
    }

    func publish(keypair: Keypair) async {
        guard Signer.canSign(keypair) else {
            publishState = .failed("Invalid signing key")
            return
        }
        guard listState == .read else {
            publishState = .failed("Your server list couldn't be read")
            return
        }
        publishState = .publishing
        let tags = servers.map { ["server", $0] }
        // Later than the one it replaces, even if this phone's clock is behind.
        let createdAt = max(NostrClock.now(), replaces + 1)

        let signed: NostrEvent
        do {
            signed = try await Signer.sign(
                keypair: keypair,
                kind: BlossomServerList.kindServerList,
                tags: tags,
                content: "",
                createdAt: createdAt
            )
        } catch {
            publishState = .failed("Signing failed: \(error.localizedDescription)")
            return
        }

        // Also the person's own write relays, where other apps look for it.
        guard let relays = await BlossomServerList.lookUp(keypair.pubkey) else {
            publishState = .failed("Your relays couldn't be looked up")
            return
        }
        let acked = await RelayPool.publish(event: signed, to: relays.all, timeout: 6)
        await EventStore.shared.persist([signed])

        if acked.isEmpty {
            publishState = .failed("No relays accepted the event")
        } else {
            replaces = createdAt
            publishState = .sent
        }
    }

    private func persist() {
        BlossomServerList.save(servers: servers, for: pubkey, createdAt: max(NostrClock.now(), replaces + 1), defaults: defaults)
    }
}

private extension String {
    func trimmingTrailingSlashes() -> String {
        var result = self
        while result.hasSuffix("/") { result.removeLast() }
        return result
    }
}
