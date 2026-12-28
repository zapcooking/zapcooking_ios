import Foundation
import Observation
import os

private let inboxLog = Logger(subsystem: "wisp", category: "inbox-mover")

/// Keeps the signed-in account's private message inbox (kind 10050) on a relay that exists.
///
/// auth.nostr1.com, which this app gave to every new account, shut down in December 2026.
/// Someone with no list gets our relay. Someone whose only inbox was the closed one is moved
/// to ours. They're asked first when they have other inboxes, or a signer app that may ask
/// them to approve it. Same rules as Android's `InboxMover` and web's `inboxMove.ts`.
///
/// Other people's apps send messages wherever this list says, so a wrong edit loses messages
/// without anyone noticing. Nothing is replaced unless enough of the account's relays answered
/// to be sure it's the newest list, and our relay has just taken a message and given it back.
@MainActor
@Observable
final class InboxMover {
    enum Problem: Equatable { case listUnknown, relayFailed, notSigned, notSaved }

    /// The card on Messages.
    enum Notice: Equatable {
        case hidden
        /// `others`: they also have inboxes that stay.
        case offer(others: Bool, problem: Problem? = nil)
        case moving
        case moved
    }

    /// What a list needs.
    nonisolated enum Need: Equatable { case nothing, newList, move, moveButAsk }

    typealias List = (tags: [[String]], createdAt: Int)

    struct Environment {
        var isActive: (_ pubkey: String) -> Bool
        var canSign: (Keypair) -> Bool
        /// A signer app may ask the person to approve each request.
        var isRemote: (Keypair) -> Bool
        /// The list this app is using now. It may never have been published. `createdAt` 0: it isn't
        /// known to be a checked one, so nothing is decided from it or signed over it.
        /// Only for the active account, so check `isActive` after every wait first. Nil is no list.
        var localList: (_ pubkey: String) -> List?
        /// They removed every inbox in a version that didn't check lists. Same rule as `localList`.
        var emptiedBefore: (_ pubkey: String) -> Bool
        var writeRelays: (_ pubkey: String) async -> RelayListRepository.WriteRelayLookup
        /// Where this app has published lists before.
        var listRelays: (_ pubkey: String) -> [String]
        var reader: RelayReader
        var sign: (Keypair, _ tags: [[String]], _ content: String, _ createdAt: Int) async throws -> NostrEvent
        /// The relays that took it. `account` may log in.
        var publish: (_ event: NostrEvent, _ relays: [String], _ account: String) async -> [String]
        /// What one relay has, logged in if it asks.
        var fetch: (_ relay: String, NostrFilter) async -> [NostrEvent]
        /// Start using a list that public relays have.
        var adopt: (NostrEvent) -> Void
        /// Read this inbox in this app only: they declined to publish it.
        var useHere: (_ relay: String, _ pubkey: String) -> Void
        var now: () -> Int
        /// When to check again after not finding out what they have.
        var retries: [Duration]

        static var live: Environment {
            Environment(
                isActive: { NostrKey.load()?.pubkey == $0 },
                canSign: { Signer.canSign($0) },
                isRemote: { $0.isRemote },
                localList: { pubkey in
                    // Loading it would put this account's lists in the place of the active one's.
                    guard NostrKey.load()?.pubkey == pubkey else { return nil }
                    RelaySettingsRepository.shared.ensureLoaded(pubkey: pubkey)
                    return RelaySettingsRepository.shared.ownListSnapshot(kind: Nip51Lists.kindDmRelays, pubkey: pubkey)
                },
                emptiedBefore: { pubkey in
                    guard NostrKey.load()?.pubkey == pubkey else { return false }
                    RelaySettingsRepository.shared.ensureLoaded(pubkey: pubkey)
                    return RelaySettingsRepository.shared.dmListWasEmptied(pubkey: pubkey)
                },
                writeRelays: { await RelayListRepository.shared.lookUpWriteRelays($0) },
                listRelays: { RelaySettingsRepository.shared.publishTargets(pubkey: $0) },
                reader: RelayReader(),
                sign: { keypair, tags, content, createdAt in
                    try await Signer.sign(
                        keypair: keypair, kind: Nip51Lists.kindDmRelays, tags: tags, content: content, createdAt: createdAt
                    )
                },
                publish: { event, relays, account in
                    await RelayPool.publish(event: event, to: relays, timeout: 8, account: .sender(account))
                },
                fetch: { relay, filter in
                    await RelayPool.query(relays: [relay], filter: filter, timeout: 10, waitForAllRelays: true)
                },
                adopt: { RelaySettingsRepository.shared.adoptDmList($0) },
                useHere: { RelaySettingsRepository.shared.useDmRelayHere($0, pubkey: $1) },
                now: { NostrClock.now() },
                retries: [.seconds(30), .seconds(120), .seconds(600)]
            )
        }
    }

    static let shared = InboxMover(env: .live)

    private(set) var notice: Notice = .hidden
    /// Whose `notice` it is.
    private(set) var account: String?

    @ObservationIgnored private let env: Environment
    @ObservationIgnored private var checking: Task<Void, Never>?
    /// "Not now" lasts until the app starts again.
    @ObservationIgnored private var dismissed: Set<String> = []
    @ObservationIgnored private var saving = false

    init(env: Environment) { self.env = env }

    func notice(for pubkey: String) -> Notice { account == pubkey ? notice : .hidden }

    func dismiss() {
        if let account { dismissed.insert(account) }
        notice = .hidden
    }

    /// Give the account an inbox, move it, or offer to. In the background: it asks several
    /// relays, and tries again a few times, since on a cold start too few may have answered.
    func start(_ keypair: Keypair) {
        // Too late: this would end the active account's check.
        guard env.isActive(keypair.pubkey) else { return }
        if account == keypair.pubkey, checking != nil { return }
        checking?.cancel()
        account = keypair.pubkey
        notice = .hidden
        checking = Task { [weak self] in
            await self?.check(keypair)
            guard let self, self.account == keypair.pubkey, !Task.isCancelled else { return }
            self.checking = nil
        }
    }

    func check(_ keypair: Keypair) async {
        // A watch-only account can't save a list.
        guard env.canSign(keypair) else { return }
        account = keypair.pubkey
        for wait in [.zero] + env.retries {
            if wait > .zero { try? await Task.sleep(for: wait) }
            guard !Task.isCancelled, env.isActive(keypair.pubkey) else { return }
            if await checkOnce(keypair) { return }
        }
    }

    /// False when it's worth trying again.
    private func checkOnce(_ keypair: Keypair) async -> Bool {
        let pubkey = keypair.pubkey
        // The usual case. Newer lists reach the app through `RelaySettingsRepository.bootstrap`.
        if let local = env.localList(pubkey), local.createdAt > 0, Self.need(of: local.tags, published: true) == .nothing,
           !Self.relays(in: local.tags).isEmpty { return true }
        guard let read = await readList(pubkey) else { return false }
        switch current(read, pubkey).need {
        case .nothing:
            if let event = read.event, env.isActive(pubkey) { env.adopt(event) }
            return true
        case .newList:
            // Not with a signer app: the test needs a login, one more request to approve.
            if !env.isRemote(keypair), await !givesMessagesBack(RelayDefaults.inbox, pubkey) { return false }
            let problem = await save(keypair, read, tags: [["relay", RelayDefaults.inbox]]) {
                // Kept in the app, so the next start doesn't ask again.
                self.env.useHere(RelayDefaults.inbox, pubkey)
            }
            return problem == nil || problem == .notSigned
        case .moveButAsk:
            offer(pubkey, others: true)
            return true
        case .move:
            if env.isRemote(keypair) {
                offer(pubkey, others: false)
                return true
            }
            return await move(keypair, asked: false)
        }
    }

    private func offer(_ pubkey: String, others: Bool) {
        guard account == pubkey, env.isActive(pubkey), !dismissed.contains(pubkey), notice == .hidden else { return }
        notice = .offer(others: others)
    }

    /// They pressed the button.
    func moveNow(_ keypair: Keypair) async {
        guard account == keypair.pubkey, env.isActive(keypair.pubkey) else { return }
        // Anything it asks relays for stays this account's, also after a switch.
        _ = await RelayRequest.$account.withValue(keypair.pubkey) { await move(keypair, asked: true) }
    }

    /// True when there's nothing left to do.
    private func move(_ keypair: Keypair, asked: Bool) async -> Bool {
        guard !saving else { return false }
        saving = true
        defer { saving = false }
        let pubkey = keypair.pubkey
        var others = if case .offer(let others, _) = notice { others } else { false }
        func show(_ new: Notice) {
            if asked, account == pubkey, env.isActive(pubkey) { notice = new }
        }
        func failed(_ problem: Problem) -> Bool {
            inboxLog.notice("inbox not moved: \(String(describing: problem), privacy: .public)")
            show(.offer(others: others, problem: problem))
            return false
        }
        show(.moving)
        guard await givesMessagesBack(RelayDefaults.inbox, pubkey) else { return failed(.relayFailed) }
        // Read just before replacing it: another app may have changed it since the check.
        guard let read = await readList(pubkey) else { return failed(.listUnknown) }
        let list = current(read, pubkey)
        let need = list.need
        if need == .nothing || need == .newList {
            // It has no closed relay any more, so it isn't ours to change.
            if let event = read.event, env.isActive(pubkey) { env.adopt(event) }
            show(Self.relays(in: list.tags).contains(where: Self.isOurs) ? .moved : .hidden)
            return true
        }
        others = need == .moveButAsk
        if others, !asked {
            offer(pubkey, others: true)
            return true
        }
        if let problem = await save(keypair, read, tags: Self.movedTags(list.tags)) { return failed(problem) }
        show(.moved)
        return true
    }

    private struct Read {
        var event: NostrEvent?
        /// Their own relays, where the list is kept.
        var relays: [String]
    }

    /// Their newest list, or none. Nil when that isn't certain: too few relays answered, one of
    /// them sent only something that isn't genuine, or
    /// this app has a newer list than they have. Also nil when another account is active by now.
    private func readList(_ pubkey: String) async -> Read? {
        let written: [String]
        switch await env.writeRelays(pubkey) {
        case .found(let relays): written = relays
        case .noList: written = []
        case .failed: return nil
        }
        let own = PlannerRelays(writeRelays: written.filter { !Self.isClosing($0) && !Self.isOurs($0) }).own
        let extra = lookupRelays(pubkey).filter { !own.contains($0) }
        let read = await env.reader.read(
            [pubkey], prefix: "inbox-list",
            filters: [NostrFilter(kinds: [Nip51Lists.kindDmRelays], authors: [pubkey], limit: OwnEventReader.versions)],
            relays: PlannerRelays(own: own, extra: extra),
            item: { $0.kind == Nip51Lists.kindDmRelays && $0.pubkey == pubkey ? pubkey : nil }
        )[pubkey]
        guard let read, read.complete, env.isActive(pubkey) else { return nil }
        let event: NostrEvent? = read.events.reduce(nil) { PlannerLogic.isNewer($1, than: $0) ? $1 : $0 }
        if event == nil, read.sentBad { return nil }
        if let event, event.createdAt < env.localList(pubkey)?.createdAt ?? 0 { return nil }
        return Read(event: event, relays: own)
    }

    /// Where other people's apps look lists up, and where this app has published them.
    private func lookupRelays(_ pubkey: String) -> [String] {
        PlannerRelays.clean(env.listRelays(pubkey) + RelayDefaults.defaults + RelayDefaults.indexers)
            .filter { !Self.isClosing($0) && !Self.isOurs($0) }
    }

    /// What the account has now, and what it needs: the published list, or when there is none, the
    /// one this app is using. Entries saved without a check are never signed, and what was only
    /// saved here can't be shown to be theirs, so other inboxes in it are left as they are.
    private func current(_ read: Read, _ pubkey: String) -> (tags: [[String]], need: Need) {
        if let event = read.event { return (event.tags, Self.need(of: event.tags, published: true)) }
        let local = env.localList(pubkey)
        if let local, local.createdAt > 0 { return (local.tags, Self.need(of: local.tags, published: true)) }
        let others = Self.relays(in: local?.tags ?? []).filter { !Self.isClosing($0) }
        return ([], others.isEmpty && !env.emptiedBefore(pubkey) ? .newList : .nothing)
    }

    /// Sign and publish `tags` in place of `read`. Nil when it's saved, which takes a relay
    /// where other people's apps look. If only the inbox itself had it, senders would keep
    /// using the old list, and the next check here would see nothing to do.
    private func save(_ keypair: Keypair, _ read: Read, tags: [[String]], declined: () -> Void = {}) async -> Problem? {
        let pubkey = keypair.pubkey
        guard env.isActive(pubkey) else { return .notSigned }
        // Newer than the one it replaces, even if that one is dated ahead.
        let replaced = max(read.event?.createdAt ?? 0, env.localList(pubkey)?.createdAt ?? 0)
        guard let createdAt = CheckedEvents.date(after: replaced, now: env.now()) else { return .notSigned }
        let event: NostrEvent
        do {
            event = try await env.sign(keypair, tags, read.event?.content ?? "", createdAt)
        } catch {
            // The signer app answered no. Not answering is a different error.
            if case Nip46.NipError.rpcError = error, env.isActive(pubkey) { declined() }
            return .notSigned
        }
        // The account can switch while a signer app is open.
        guard event.pubkey == pubkey, env.isActive(pubkey) else { return .notSigned }
        let relays = read.relays + lookupRelays(pubkey).filter { !read.relays.contains($0) }
        guard await !env.publish(event, relays, pubkey).isEmpty, env.isActive(pubkey) else { return .notSaved }
        env.adopt(event)
        _ = await env.publish(event, [RelayDefaults.inbox], pubkey)
        return nil
    }

    /// Send the account a message through `relay`, and read it back logged in as them.
    private func givesMessagesBack(_ relay: String, _ pubkey: String) async -> Bool {
        let now = env.now(), key = Schnorr.randomPrivkey()
        guard let sender = try? Schnorr.xonlyPubkey(privkey32: key),
              let test = try? NostrEvent.sign(
                  privkey32: key, pubkey: Hex.encode(sender), kind: Nip17.Kind.giftWrap, createdAt: now,
                  // Not a real message, so apps skip it. The relay deletes it after 10 minutes.
                  tags: [["p", pubkey], ["expiration", String(now + 600)]], content: "test"
              ),
              await !env.publish(test, [relay], pubkey).isEmpty else { return false }
        let filter = NostrFilter(kinds: [Nip17.Kind.giftWrap], ids: [test.id], pTags: [pubkey])
        return await env.fetch(relay, filter).contains { $0.id == test.id && $0.sig == test.sig }
    }

    // MARK: - The list

    nonisolated private static func isRelay(_ tag: [String]) -> Bool {
        tag.count >= 2 && (tag[0] == "relay" || tag[0] == "r")
    }

    nonisolated private static func relays(in tags: [[String]]) -> [String] { tags.filter(isRelay).map { $0[1] } }

    nonisolated static func isClosing(_ url: String) -> Bool {
        RelayDecommission.host(of: url) == RelayDecommission.host(of: RelayDefaults.closedInbox)
    }

    nonisolated private static func isOurs(_ url: String) -> Bool {
        RelayDecommission.host(of: url) == RelayDecommission.host(of: RelayDefaults.inbox)
    }

    /// What to do about the list with these `tags`. A `published` list without relays is their choice.
    nonisolated static func need(of tags: [[String]], published: Bool) -> Need {
        let relays = relays(in: tags)
        if relays.isEmpty { return published ? .nothing : .newList }
        if !relays.contains(where: isClosing) { return .nothing }
        return relays.allSatisfy(isClosing) ? .move : .moveButAsk
    }

    /// Our relay in the closed one's place. Everything else stays.
    nonisolated static func movedTags(_ tags: [[String]]) -> [[String]] {
        var listed = tags.contains { isRelay($0) && isOurs($0[1]) }
        return tags.compactMap { tag in
            guard isRelay(tag), isClosing(tag[1]) else { return tag }
            if listed { return nil }
            listed = true
            return [tag[0], RelayDefaults.inbox]
        }
    }
}
