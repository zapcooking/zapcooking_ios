import Foundation
import Testing
@testable import wisp

/// The inbox list says where everyone else sends this account's private messages, so a wrong
/// edit loses messages silently. Runs the real mover and relay reader against made-up relays.
@MainActor
struct InboxMoverTests {
    private enum Mode { case answers, silent, refuses, down }

    private static let ours = RelayDefaults.inbox, closed = RelayDefaults.closedInbox
    private static let other = "wss://inbox.example.com"

    @MainActor
    private final class World {
        let me: Keypair
        var active: String
        var remote = false, canSign = true, declines = false
        var refusal: Error = Nip46.NipError.rpcError("no")
        var writeRelays: RelayListRepository.WriteRelayLookup = .noList
        var modes: [String: Mode] = [:]
        var all: Mode = .answers
        /// Relay, or "*" for all, to event.
        var events: [(on: String, event: NostrEvent)] = []
        var refusesSaves: Set<String> = []
        var published: [(relay: String, event: NostrEvent)] = []
        var local: InboxMover.List?
        var adopted: [NostrEvent] = []
        var usedHere: [String] = []
        var asked = 0
        var whileSigning: () -> Void = {}
        var onTest: () -> Void = {}
        private var time: TimeInterval = 0

        init() throws {
            let key = Schnorr.randomPrivkey()
            me = Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: key)))
            active = me.pubkey
        }

        func mode(_ relay: String) -> Mode { modes[relay] ?? all }

        @discardableResult
        func has(_ tags: [[String]], on relay: String = "*", at createdAt: Int = 1_700_000_000) async throws -> NostrEvent {
            let event = try await Signer.sign(keypair: me, kind: 10050, tags: tags, content: "", createdAt: createdAt)
            events.append((relay, event))
            return event
        }

        func uses(_ urls: String..., at createdAt: Int = 0) { local = (urls.map { ["relay", $0] }, createdAt) }

        var lists: [(relay: String, event: NostrEvent)] { published.filter { $0.event.kind == 10050 } }

        lazy var mover = InboxMover(env: .init(
            isActive: { [unowned self] in active == $0 },
            canSign: { [unowned self] _ in canSign },
            isRemote: { [unowned self] _ in remote },
            localList: { [unowned self] _ in local },
            writeRelays: { [unowned self] _ in writeRelays },
            listRelays: { _ in ["wss://relay.nos.social"] },
            reader: RelayReader(
                transport: RelayReadTransport(
                    subscribe: { [unowned self] _, relays, _, sink in
                        for relay in relays {
                            switch mode(relay) {
                            case .answers:
                                for (on, event) in events where event.kind == 10050 && (on == "*" || on == relay) {
                                    sink.onEvent(event, relay)
                                }
                                sink.onEose(relay)
                            case .refuses: sink.onClosed(relay, "error: try later")
                            case .silent, .down: break
                            }
                        }
                    },
                    connected: { [unowned self] _ in
                        Set(PlannerRelays.clean(RelayDefaults.defaults + RelayDefaults.indexers).filter { mode($0) != .down })
                    },
                    unsubscribe: { _ in }
                ),
                clock: PlannerClock(now: { [unowned self] in time }, sleep: { [unowned self] in time += $0 })
            ),
            sign: { [unowned self] keypair, tags, content, createdAt in
                asked += 1
                if declines { throw refusal }
                defer { whileSigning() }
                return try await Signer.sign(keypair: keypair, kind: 10050, tags: tags, content: content, createdAt: createdAt)
            },
            publish: { [unowned self] event, relays, _ in
                published += relays.map { ($0, event) }
                if event.kind == 1059 { onTest() }
                let took = relays.filter { mode($0) != .down && !refusesSaves.contains($0) }
                events += took.map { ($0, event) }
                return took
            },
            fetch: { [unowned self] relay, filter in
                mode(relay) == .answers ? events.filter { $0.on == relay && filter.ids?.contains($0.event.id) == true }.map(\.event) : []
            },
            adopt: { [unowned self] in adopted.append($0); local = ($0.tags, $0.createdAt) },
            useHere: { [unowned self] relay, _ in usedHere.append(relay); local = ([["relay", relay]], 0) },
            now: { 1_800_000_000 },
            retries: []
        ))
    }

    private func relay(_ url: String) -> [String] { ["relay", url] }

    // MARK: - No list

    @Test func noList_getsOurRelay() async throws {
        let world = try World()
        await world.mover.check(world.me)
        #expect(world.adopted.map(\.tags) == [[relay(Self.ours)]])
        #expect(Set(RelayDefaults.defaults + [Self.ours, "wss://purplepag.es"]).isSubset(of: world.lists.map(\.relay)))
    }

    @Test func ourRelay_isGivenToNobody_whileItsDown() async throws {
        let world = try World()
        world.modes[Self.ours] = .down
        await world.mover.check(world.me)
        #expect(world.lists.isEmpty && world.adopted.isEmpty)
    }

    @Test func aDeclinedNewList_isAskedAboutOnce() async throws {
        let world = try World()
        world.remote = true
        world.declines = true
        for _ in 0..<3 { await world.mover.check(world.me) }
        #expect(world.asked == 1)
        #expect(world.published.isEmpty, "nor a login to test our relay")
        #expect(world.usedHere == [Self.ours])
        // A signer app that doesn't answer hasn't declined.
        let quiet = try World()
        quiet.remote = true
        quiet.declines = true
        quiet.refusal = Nip46.NipError.timeout(method: "sign_event")
        for _ in 0..<2 { await quiet.mover.check(quiet.me) }
        #expect(quiet.asked == 2)
        #expect(quiet.usedHere.isEmpty)
    }

    @Test func noAnswer_neverMeansNoList() async throws {
        for mode in [Mode.silent, .refuses, .down] {
            let world = try World()
            world.all = mode
            await world.mover.check(world.me)
            #expect(world.published.isEmpty)
        }
    }

    @Test func oneAnswerOfThree_isNotEnough() async throws {
        let world = try World()
        for relay in RelayDefaults.defaults.dropFirst() { world.modes[relay] = .silent }
        await world.mover.check(world.me)
        #expect(world.published.isEmpty)
    }

    /// On a new phone. Their list may be on relays that only their relay list names.
    @Test func unknownWriteRelays_neverMeanNoList() async throws {
        let world = try World()
        world.writeRelays = .failed
        await world.mover.check(world.me)
        #expect(world.published.isEmpty)
    }

    @Test func listFromAnotherApp_isKeptAndUsed() async throws {
        let world = try World()
        let theirs = try await world.has([relay(Self.other)])
        await world.mover.check(world.me)
        #expect(world.published.isEmpty)
        #expect(world.adopted.map(\.id) == [theirs.id])
    }

    @Test func emptiedList_staysEmpty() async throws {
        let published = try World()
        try await published.has([])
        await published.mover.check(published.me)
        #expect(published.published.isEmpty)
        // Emptied here, but no relay got it.
        let here = try World()
        here.uses(at: 1_700_000_000)
        await here.mover.check(here.me)
        #expect(here.published.isEmpty)
    }

    /// They removed every inbox here, and the relays that answer still have the old list or none.
    @Test(arguments: [true, false]) func removedInboxes_areNeverGivenBack(relaysHaveTheOldList: Bool) async throws {
        let world = try World()
        if relaysHaveTheOldList { try await world.has([relay(Self.closed)], at: 1_700_000_000) }
        world.uses(at: 1_700_000_100)
        await world.mover.check(world.me)
        await world.mover.moveNow(world.me)
        #expect(world.lists.isEmpty && world.adopted.isEmpty)
    }

    @Test func watchOnly_isLeftAlone() async throws {
        let world = try World()
        world.canSign = false
        await world.mover.check(world.me)
        #expect(world.published.isEmpty)
    }

    // MARK: - Moving

    @Test func onlyTheClosedInbox_isMoved_andTheRestStays() async throws {
        let world = try World()
        let old = try await world.has([["alt", "mine"], relay(Self.closed)], at: 1_800_000_500)
        world.uses(Self.closed, at: old.createdAt)
        await world.mover.check(world.me)
        let list = try #require(world.adopted.last)
        #expect(list.tags == [["alt", "mine"], relay(Self.ours)])
        #expect(list.createdAt > old.createdAt)
        #expect(list.hasValidSignature())
        #expect(world.mover.notice == .hidden)
        // The test message went only to our relay, for this account, with an end date.
        let tests = world.published.filter { $0.event.kind == 1059 }
        #expect(tests.map(\.relay) == [Self.ours])
        #expect(tests.first?.event.tags == [["p", world.me.pubkey], ["expiration", "1800000600"]])
    }

    @Test(arguments: [true, false]) func nothingChanges_untilOurRelayGivesAMessageBack(isDown: Bool) async throws {
        let world = try World()
        try await world.has([relay(Self.closed)])
        world.modes[Self.ours] = isDown ? .down : .silent
        await world.mover.check(world.me)
        #expect(world.lists.isEmpty && world.adopted.isEmpty)
        await world.mover.moveNow(world.me)
        #expect(world.lists.isEmpty)
        #expect(world.mover.notice == .offer(others: false, problem: .relayFailed))
        world.modes[Self.ours] = nil
        await world.mover.moveNow(world.me)
        #expect(world.mover.notice == .moved)
        #expect(world.adopted.map(\.tags) == [[relay(Self.ours)]])
    }

    @Test func tooFewAnswers_changeNothing() async throws {
        let world = try World()
        await world.mover.check(world.me)
        world.published = []
        world.events = []
        try await world.has([relay(Self.closed)])
        world.uses(Self.closed)
        for relay in RelayDefaults.defaults.dropFirst() { world.modes[relay] = .silent }
        world.events = world.events.map { ("wss://nos.lol.example", $0.event) }
        await world.mover.moveNow(world.me)
        #expect(world.lists.isEmpty)
        #expect(world.mover.notice == .offer(others: false, problem: .listUnknown))
    }

    @Test func notSaved_untilAPublicRelayHasIt() async throws {
        let world = try World()
        try await world.has([relay(Self.closed)])
        world.uses(Self.closed)
        world.refusesSaves = Set(RelayDefaults.defaults + RelayDefaults.indexers + ["wss://relay.nos.social"])
        await world.mover.check(world.me)
        await world.mover.moveNow(world.me)
        #expect(world.adopted.isEmpty)
        #expect(world.mover.notice == .offer(others: false, problem: .notSaved))
        #expect(!world.lists.contains { $0.relay == Self.ours }, "our relay would hide that it failed")
    }

    @Test(arguments: ["wss://nos.lol", "wss://purplepag.es"])
    func newerListFromAnotherApp_wins(on host: String) async throws {
        let world = try World()
        try await world.has([relay(Self.closed)])
        let newer = try await world.has([relay(Self.other)], on: host, at: 1_700_000_100)
        world.uses(Self.closed)
        await world.mover.check(world.me)
        #expect(world.lists.isEmpty)
        #expect(world.adopted.map(\.id) == [newer.id])
    }

    /// The relay with the newer list doesn't answer, and the others still have the old one.
    @Test func olderList_neverReplacesOneThisAppHasSeen() async throws {
        let world = try World()
        try await world.has([relay(Self.closed)], at: 1_700_000_000)
        world.uses(Self.other, Self.closed, at: 1_700_000_100)
        await world.mover.check(world.me)
        #expect(world.mover.notice == .hidden)
        await world.mover.moveNow(world.me)
        #expect(world.mover.notice == .offer(others: false, problem: .listUnknown))
        #expect(world.lists.isEmpty && world.adopted.isEmpty)
    }

    @Test func aListOnlyThisAppStillHas_keepsItsOtherInboxes() async throws {
        let world = try World()
        world.uses(Self.other, Self.closed, at: 1_800_000_500)
        await world.mover.check(world.me)
        #expect(world.mover.notice == .offer(others: true))
        await world.mover.moveNow(world.me)
        #expect(world.adopted.map(\.tags) == [[relay(Self.other), relay(Self.ours)]])
        #expect(world.adopted.map(\.createdAt) == [1_800_000_501])
    }

    // MARK: - Asking first

    @Test func otherInboxes_areAskedAbout_andStay() async throws {
        let world = try World()
        try await world.has([relay(Self.other), relay(Self.closed)])
        await world.mover.check(world.me)
        #expect(world.mover.notice == .offer(others: true))
        #expect(world.published.isEmpty)
        await world.mover.moveNow(world.me)
        #expect(world.adopted.map(\.tags) == [[relay(Self.other), relay(Self.ours)]])
        #expect(world.mover.notice == .moved)
    }

    @Test func inboxAddedDuringTheCheck_isAskedAboutToo() async throws {
        let world = try World()
        try await world.has([relay(Self.closed)])
        let both = try await Signer.sign(
            keypair: world.me, kind: 10050, tags: [relay(Self.other), relay(Self.closed)], content: "", createdAt: 1_700_000_100
        )
        world.onTest = { [unowned world] in world.events.append(("*", both)) }
        await world.mover.check(world.me)
        #expect(world.lists.isEmpty)
        #expect(world.mover.notice == .offer(others: true))
    }

    @Test func signerApp_isAskedForNothing_untilTheButton() async throws {
        let world = try World()
        try await world.has([relay(Self.closed)])
        world.remote = true
        world.declines = true
        await world.mover.check(world.me)
        #expect(world.asked == 0 && world.published.isEmpty)
        #expect(world.mover.notice == .offer(others: false))
        await world.mover.moveNow(world.me)
        #expect(world.mover.notice == .offer(others: false, problem: .notSigned))
        #expect(world.adopted.isEmpty)
        world.declines = false
        await world.mover.moveNow(world.me)
        #expect(world.adopted.map(\.tags) == [[relay(Self.ours)]])
    }

    @Test func notNow_lastsForThisAccount() async throws {
        let world = try World()
        try await world.has([relay(Self.other), relay(Self.closed)])
        await world.mover.check(world.me)
        world.mover.dismiss()
        await world.mover.check(world.me)
        #expect(world.mover.notice == .hidden)
    }

    // MARK: - Another account

    @Test func accountNoLongerOpen_isLeftAlone() async throws {
        let world = try World()
        try await world.has([relay(Self.closed)])
        world.active = "someone else"
        await world.mover.check(world.me)
        await world.mover.moveNow(world.me)
        #expect(world.published.isEmpty)
    }

    @Test func accountChangedWhileSigning_publishesNothing() async throws {
        let world = try World()
        try await world.has([relay(Self.closed)])
        world.whileSigning = { [unowned world] in world.active = "someone else" }
        await world.mover.check(world.me)
        #expect(world.asked == 1)
        #expect(world.lists.isEmpty && world.adopted.isEmpty)
    }

    // MARK: - The list itself

    @Test func whatEachListNeeds() {
        func need(_ urls: String..., published: Bool = true) -> InboxMover.Need {
            InboxMover.need(of: urls.map(relay), published: published)
        }
        #expect(need(published: false) == .newList)
        #expect(need() == .nothing)
        #expect(need(Self.ours) == .nothing)
        #expect(need("WSS://Auth.nostr1.com:443/") == .move)
        #expect(need(Self.closed, Self.ours) == .moveButAsk)
    }

    @Test func ourRelay_isNeverListedTwice() {
        #expect(InboxMover.movedTags([relay(Self.ours), relay(Self.closed)]) == [relay(Self.ours)])
        #expect(InboxMover.movedTags([relay(Self.closed), relay(Self.closed + "/")]) == [relay(Self.ours)])
    }

    // MARK: - Messages

    @Test func anInboxUsedOnlyHere_givesWayToAPublishedList() async throws {
        let world = try World()
        let pubkey = world.me.pubkey, settings = RelaySettingsRepository.shared
        settings.ensureLoaded(pubkey: pubkey)
        defer { for key in ["dm", "dm_ts"] { UserDefaults.standard.removeObject(forKey: "relay_settings_\(key)_\(pubkey)") } }
        settings.useDmRelayHere(Self.ours, pubkey: pubkey)
        #expect(settings.dmRelays == [Self.ours])
        settings.adoptDmList(try await world.has([relay(Self.other)]))
        #expect(settings.dmRelays == [Self.other])
        settings.useDmRelayHere(Self.ours, pubkey: pubkey)
        #expect(settings.dmRelays == [Self.other])
    }

    @Test func messages_readANewInbox_withoutARestart() async throws {
        let world = try World()
        let me = world.me, settings = RelaySettingsRepository.shared
        settings.ensureLoaded(pubkey: me.pubkey)
        defer { for key in ["dm", "dm_ts"] { UserDefaults.standard.removeObject(forKey: "relay_settings_\(key)_\(me.pubkey)") } }
        settings.adoptDmList(try await world.has([relay(Self.other)]))
        var opened: [(relays: [String], id: String)] = []
        let messages = MessagesViewModel(keypair: me, repo: DmRepository(), requests: AccountRequests(
            isActive: { $0 == me.pubkey },
            readRelays: { _ in ["wss://read.example.com"] },
            subscribe: { relays, _, id, _ in
                opened.append((relays, id))
                return RelaySubscription(id: id)
            }
        ))
        await messages.start()
        await messages.followInboxList()
        #expect(opened.map(\.relays) == [[Self.other, "wss://read.example.com"]], "nothing new, nothing opened")
        settings.adoptDmList(try await world.has([relay(Self.other), relay(Self.ours)], at: 1_700_000_100))
        await messages.followInboxList()
        #expect(opened.map(\.relays) == [[Self.other, "wss://read.example.com"], [Self.ours]], "the first ones stay connected")
        #expect(Set(opened.map(\.id)).count == 2)
        messages.stop()
    }
}
