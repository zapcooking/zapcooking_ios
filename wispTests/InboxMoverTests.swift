import Foundation
import Observation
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
        var emptiedBefore = false
        var adopted: [NostrEvent] = []
        var usedHere: [String] = []
        var asked = 0
        var whileSigning: () -> Void = {}
        var onTest: () -> Void = {}
        var onRead: () -> Void = {}
        /// Looks the general list up through the app's own reader, instead of using `writeRelays`.
        var looksUpWriteRelays = false
        /// Times the list was asked for while another account was active.
        var foreignReads = 0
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

        private(set) lazy var reader = RelayReader(
            transport: RelayReadTransport(
                subscribe: { [unowned self] _, relays, filters, sink in
                    onRead()
                    for relay in relays {
                        switch mode(relay) {
                        case .answers:
                            // Newest first, and no more than asked for, as relays do.
                            for filter in filters {
                                let found = events.filter { ($0.0 == "*" || $0.0 == relay) && filter.kinds?.contains($0.1.kind) == true }
                                    .map(\.1).sorted { $0.createdAt > $1.createdAt }
                                for event in found.prefix(filter.limit ?? .max) { sink.onEvent(event, relay) }
                            }
                            sink.onEose(relay)
                        case .refuses: sink.onClosed(relay, "error: try later")
                        case .silent, .down: break
                        }
                    }
                },
                connected: { [unowned self] _ in
                    Set(PlannerRelays.clean(RelayDefaults.defaults + RelayDefaults.indexers + ["wss://empty.example.com"]).filter { mode($0) != .down })
                },
                unsubscribe: { _ in }
            ),
            clock: PlannerClock(now: { [unowned self] in time }, sleep: { [unowned self] in time += $0 })
        )

        lazy var mover = InboxMover(env: .init(
            isActive: { [unowned self] in active == $0 },
            canSign: { [unowned self] _ in canSign },
            isRemote: { [unowned self] _ in remote },
            localList: { [unowned self] pubkey in
                if active != pubkey { foreignReads += 1 }
                return local
            },
            emptiedBefore: { [unowned self] _ in emptiedBefore },
            writeRelays: { [unowned self] pubkey in
                guard looksUpWriteRelays else { return writeRelays }
                return await RelayListRepository(lookup: OwnEventReader(reader: reader, extra: { _ in [] })).lookUpWriteRelays(pubkey)
            },
            listRelays: { _ in ["wss://relay.nos.social"] },
            reader: reader,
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

    // MARK: - A list saved by a version that didn't check it

    /// Its relays and date can't be trusted, so the genuine list decides.
    @Test(arguments: [1_600_000_000, 1_700_000_100]) func uncheckedList_neverHidesTheGenuineOne(genuineDate: Int) async throws {
        let world = try World()
        try await world.has([relay(Self.closed)], at: genuineDate)
        world.uses(Self.other)
        await world.mover.check(world.me)
        #expect(world.adopted.map(\.tags) == [[relay(Self.ours)]])
    }

    /// Nothing is published for certain.
    @Test func uncheckedList_isNeverSigned() async throws {
        let closed = try World()
        closed.local = ([["alt", "saved"], relay(Self.closed)], 0)
        await closed.mover.check(closed.me)
        #expect(closed.adopted.map(\.tags) == [[relay(Self.ours)]])
        #expect(closed.adopted.map(\.createdAt) == [1_800_000_000])

        for saved in [[Self.other], [Self.other, Self.closed]] {
            let others = try World()
            others.local = (saved.map(relay), 0)
            await others.mover.check(others.me)
            await others.mover.moveNow(others.me)
            #expect(others.lists.isEmpty && others.adopted.isEmpty)
            #expect(others.mover.notice == .hidden)
        }

        let emptied = try World()
        emptied.emptiedBefore = true
        for _ in 0..<2 { await emptied.mover.check(emptied.me) }
        await emptied.mover.moveNow(emptied.me)
        #expect(emptied.lists.isEmpty && emptied.adopted.isEmpty)
    }

    @Test func emptiedBefore_survivesTheUpdate_untilACheckedListArrives() async throws {
        let world = try World(), pubkey = world.me.pubkey
        defer { forget(pubkey) }
        UserDefaults.standard.set([String](), forKey: "relay_settings_dm_\(pubkey)")
        UserDefaults.standard.set(1_700_000_000, forKey: "relay_settings_dm_ts_\(pubkey)")
        for _ in 0..<2 {
            let settings = RelaySettingsRepository()
            settings.ensureLoaded(pubkey: pubkey)
            #expect(settings.dmListWasEmptied(pubkey: pubkey))
            #expect(settings.ownListSnapshot(kind: 10050, pubkey: pubkey) == nil)
        }
        let settings = RelaySettingsRepository()
        settings.ensureLoaded(pubkey: pubkey)
        settings.adoptDmList(try await world.has([relay(Self.other)]))
        #expect(!settings.dmListWasEmptied(pubkey: pubkey))
        #expect(settings.dmRelays == [Self.other])
    }

    @Test func aGeneralListThatCantBeRead_neverMeansNoInbox() async throws {
        for mode in [Mode.silent, .refuses, .down] {
            let world = try World()
            world.looksUpWriteRelays = true
            world.all = mode
            await world.mover.check(world.me)
            #expect(world.published.isEmpty)
        }
    }

    @Test func aNewMemberWithoutAGeneralList_getsAnInbox() async throws {
        let world = try World()
        world.looksUpWriteRelays = true
        await world.mover.check(world.me)
        #expect(world.adopted.map(\.tags) == [[relay(Self.ours)]])
    }

    /// Only a bad one arrived, so nothing is signed.
    @Test func onlyABadInboxList_isNeverTakenForNone() async throws {
        let world = try World()
        world.events.append(("*", NostrEvent(
            id: String(repeating: "0", count: 64), pubkey: world.me.pubkey, kind: 10050, createdAt: 1_700_000_200,
            tags: [relay("wss://bad.example.com")], content: "", sig: String(repeating: "0", count: 128)
        )))
        await world.mover.check(world.me)
        await world.mover.moveNow(world.me)
        #expect(world.lists.isEmpty && world.adopted.isEmpty)

        try await world.has([relay(Self.closed)], at: 1_700_000_100)
        await world.mover.check(world.me)
        #expect(world.adopted.map(\.tags) == [[relay(Self.ours)]], "the genuine one behind it is found")
    }

    /// The genuine inbox list is on the built-in relays.
    @Test func aBadGeneralList_doesntDecideWhereToLook() async throws {
        let world = try World()
        world.looksUpWriteRelays = true
        world.events.append(("*", NostrEvent(
            id: String(repeating: "0", count: 64), pubkey: world.me.pubkey, kind: 10002, createdAt: 1_700_000_200,
            tags: [["r", "wss://empty.example.com"]], content: "", sig: String(repeating: "0", count: 128)
        )))
        for relay in RelayDefaults.defaults { world.modes[relay] = .silent }
        await world.mover.check(world.me)
        #expect(world.published.isEmpty)
    }

    @Test func aCheckedList_isntReadAgain_alsoAfterARestart() async throws {
        let world = try World(), pubkey = world.me.pubkey
        defer { forget(pubkey) }
        let list = try await world.has([relay(Self.other)])
        #expect(await RelaySettingsRepository().fetchLists(pubkey: pubkey, sync: false) { _, _ in [list] })
        var reads = 0
        world.onRead = { reads += 1 }
        let restarted = RelaySettingsRepository()
        restarted.ensureLoaded(pubkey: pubkey)
        world.local = restarted.ownListSnapshot(kind: 10050, pubkey: pubkey)
        await world.mover.check(world.me)
        #expect(reads == 0)
        #expect(world.published.isEmpty)
    }

    /// Nothing can come after the largest date, so nothing is signed over it.
    @Test func aListWithTheLargestDate_isLeftAlone() async throws {
        let world = try World()
        try await world.has([relay(Self.closed)], at: .max)
        await world.mover.check(world.me)
        #expect(world.asked == 0 && world.lists.isEmpty)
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

    /// Reading the list loads that account's settings in the place of the active one's.
    @Test(arguments: [true, false], [true, false])
    func accountChangedDuringTheCheck_isNotReadAnyMore(whileReading: Bool, button: Bool) async throws {
        let world = try World()
        try await world.has([relay(Self.closed)])
        world.uses(Self.closed, at: 1_700_000_000)
        if button {
            world.modes[Self.ours] = .down
            await world.mover.check(world.me)
            world.modes[Self.ours] = nil
        }
        let leave = { [unowned world] in world.active = "someone else" }
        if whileReading { world.onRead = leave } else { world.onTest = leave }
        if button { await world.mover.moveNow(world.me) } else { await world.mover.check(world.me) }
        #expect(world.active != world.me.pubkey)
        #expect(world.foreignReads == 0)
        #expect(world.asked == 0 && world.lists.isEmpty && world.adopted.isEmpty)
    }

    @Test func aLateStart_leavesTheNewAccountsCheckAlone() async throws {
        let world = try World(), late = try World()
        world.mover.start(world.me)
        world.mover.start(late.me)
        #expect(world.mover.account == world.me.pubkey)
    }

    @Test func settingsOfAnAccountThatIsNotActive_areNotLoaded() async throws {
        let a = try World(), b = try World(), settings = RelaySettingsRepository.shared
        defer { [a, b].forEach { forget($0.me.pubkey) } }
        /// The app on this simulator can load its own account's settings during a wait, so this
        /// looks for A's and not for B's.
        func loadedA() -> Bool { settings.ownListSnapshot(kind: 10050, pubkey: a.me.pubkey) != nil }
        keep([Self.closed], for: a.me.pubkey)
        settings.ensureLoaded(pubkey: a.me.pubkey)
        #expect(loadedA())
        settings.ensureLoaded(pubkey: b.me.pubkey)
        // Neither is signed in on this simulator.
        #expect(InboxMover.Environment.live.localList(a.me.pubkey) == nil && !loadedA())
        // Its search takes seconds, so look for any change meanwhile.
        var changed = false
        withObservationTracking { _ = settings.dmRelays } onChange: { MainActor.assumeIsolated { changed = true } }
        await settings.bootstrap(keypair: a.me)
        #expect(!changed && !loadedA())
        // Messages of A, with the switch to B while it looks up A's relays.
        var active = a.me.pubkey
        let messages = MessagesViewModel(keypair: a.me, repo: DmRepository(), requests: AccountRequests(
            isActive: { $0 == active },
            readRelays: { _ in active = b.me.pubkey; return [] },
            subscribe: { _, _, id, _ in RelaySubscription(id: id) }
        ))
        await messages.start()
        #expect(!loadedA())
        messages.stop()
    }

    @Test func messages_followAnInboxList_onlyForTheActiveAccount() async throws {
        let a = try World(), b = try World(), settings = RelaySettingsRepository.shared
        defer { [a, b].forEach { forget($0.me.pubkey) } }
        keep([Self.closed], for: a.me.pubkey)
        var active = a.me.pubkey, leaves = false, opened = 0
        let messages = MessagesViewModel(keypair: a.me, repo: DmRepository(), requests: AccountRequests(
            isActive: { $0 == active },
            readRelays: { _ in
                if leaves {
                    active = b.me.pubkey
                    settings.ensureLoaded(pubkey: b.me.pubkey)
                }
                return []
            },
            subscribe: { _, _, id, _ in opened += 1; return RelaySubscription(id: id) }
        ))
        settings.ensureLoaded(pubkey: a.me.pubkey)
        await messages.start()
        #expect(opened == 1)
        leaves = true
        await messages.followInboxList()
        #expect(settings.ownListSnapshot(kind: 10050, pubkey: a.me.pubkey) == nil, "A's weren't loaded again")
        #expect(opened == 1)
        messages.stop()
    }

    /// Even if A's settings are the loaded ones, B's changes go to B's own list.
    @Test func addingAnInbox_neverMixesAccounts() async throws {
        let a = try World(), b = try World(), settings = RelaySettingsRepository.shared
        // A key that can't sign, so nothing is published.
        let watching = Keypair(privkey: "", pubkey: b.me.pubkey)
        try #require(!Signer.canSign(watching))
        defer { [a, b].forEach { forget($0.me.pubkey) } }
        let ofA = try await a.has([relay(Self.closed)])
        // No waits from here on: the app on this simulator could load its own settings.
        settings.ensureLoaded(pubkey: a.me.pubkey)
        settings.adoptDmList(ofA)
        settings.addDmRelay(Self.other, keypair: watching)
        #expect(settings.dmRelays == [Self.other])
        settings.ensureLoaded(pubkey: a.me.pubkey)
        settings.removeDmRelay(Self.other, keypair: watching)
        settings.ensureLoaded(pubkey: a.me.pubkey)
        #expect(settings.dmRelays == [Self.closed])
        settings.ensureLoaded(pubkey: b.me.pubkey)
        #expect(settings.dmRelays.isEmpty)
    }

    // MARK: - After "Sync Relay List"

    /// As if the app had this list from before. Without one, "nothing loaded" looks the same.
    private func keep(_ relays: [String], for pubkey: String) {
        UserDefaults.standard.set(relays, forKey: "relay_settings_dm_\(pubkey)")
        UserDefaults.standard.set(1_700_000_000, forKey: "relay_settings_dm_ts_\(pubkey)")
        CheckedMark.set(10050, pubkey, date: 1_700_000_000)
    }

    private func forget(_ pubkey: String) {
        for key in ["general", "dm", "search", "blocked"] {
            UserDefaults.standard.removeObject(forKey: "relay_settings_\(key)_\(pubkey)")
            UserDefaults.standard.removeObject(forKey: "relay_settings_\(key)_ts_\(pubkey)")
            UserDefaults.standard.removeObject(forKey: CheckedMark.oldKey("relay_settings_\(key)_\(pubkey)"))
        }
        UserDefaults.standard.removeObject(forKey: "relay_settings_dm_emptied_\(pubkey)")
        UserDefaults.standard.removeObject(forKey: "relaylist_\(pubkey)")
        for kind in [10002, 10006, 10007, 10050] { CheckedMark.set(kind, pubkey, date: 0) }
    }

    /// The app has `here`, dated 100 seconds after the list the relays that answer have.
    private func sync(_ world: World, here: [String], relays: [String]?) async throws -> RelaySettingsRepository {
        let settings = RelaySettingsRepository()
        settings.ensureLoaded(pubkey: world.me.pubkey)
        settings.adoptDmList(try await Signer.sign(
            keypair: world.me, kind: 10050, tags: here.map(relay), content: "", createdAt: 1_700_000_100
        ))
        if let relays { try await world.has(relays.map(relay)) }
        #expect(await settings.fetchLists(pubkey: world.me.pubkey, sync: true) { _, _ in world.events.map(\.event) })
        world.local = settings.ownListSnapshot(kind: 10050, pubkey: world.me.pubkey)
        return settings
    }

    @Test func afterASync_anOlderListStillReplacesNothing() async throws {
        let world = try World()
        defer { forget(world.me.pubkey) }
        let settings = try await sync(world, here: [Self.other, Self.closed], relays: [Self.closed])
        #expect(settings.dmRelays == [Self.other, Self.closed])
        await world.mover.check(world.me)
        await world.mover.moveNow(world.me)
        #expect(world.lists.isEmpty && world.adopted.isEmpty)
    }

    @Test(arguments: [true, false]) func afterASync_removedInboxesStayRemoved(relaysHaveTheOldList: Bool) async throws {
        let world = try World()
        defer { forget(world.me.pubkey) }
        let settings = try await sync(world, here: [], relays: relaysHaveTheOldList ? [Self.closed] : nil)
        #expect(settings.dmRelays.isEmpty)
        await world.mover.check(world.me)
        await world.mover.moveNow(world.me)
        #expect(world.lists.isEmpty && world.adopted.isEmpty)
    }

    @Test func sync_takesNewerLists_andTheSameOneAgain() async throws {
        let world = try World(), pubkey = world.me.pubkey, dmKey = "relay_settings_dm_\(world.me.pubkey)"
        defer { forget(pubkey) }
        let list = try await world.has([relay(Self.other)])
        let settings = RelaySettingsRepository()
        #expect(await settings.fetchLists(pubkey: pubkey, sync: true) { _, _ in [list] })
        #expect(settings.dmRelays == [Self.other])
        // Changed on this phone only, with the list's date.
        UserDefaults.standard.set([Self.ours], forKey: dmKey)
        let again = RelaySettingsRepository()
        #expect(await again.fetchLists(pubkey: pubkey, sync: false) { _, _ in [list] })
        #expect(again.dmRelays == [Self.ours])
        #expect(await again.fetchLists(pubkey: pubkey, sync: true) { _, _ in [list] })
        #expect(again.dmRelays == [Self.other])
        // The other lists still come back whatever their date, as before.
        let search = try await Signer.sign(
            keypair: world.me, kind: 10007, tags: [relay(Self.other)], content: "", createdAt: 1_600_000_000
        )
        UserDefaults.standard.set(1_700_000_000, forKey: "relay_settings_search_ts_\(pubkey)")
        CheckedMark.set(10007, pubkey, date: 1_700_000_000)
        let third = RelaySettingsRepository()
        #expect(await third.fetchLists(pubkey: pubkey, sync: false) { _, _ in [search] })
        #expect(third.searchRelays.isEmpty)
        #expect(await third.fetchLists(pubkey: pubkey, sync: true) { _, _ in [search] })
        #expect(third.searchRelays == [Self.other])
    }

    @Test func listsThatArriveAfterASwitch_areDropped() async throws {
        let a = try World(), b = try World(), settings = RelaySettingsRepository()
        defer { [a, b].forEach { forget($0.me.pubkey) } }
        let list = try await a.has([relay(Self.closed)])
        let used = await settings.fetchLists(pubkey: a.me.pubkey, sync: true) { _, _ in
            settings.ensureLoaded(pubkey: b.me.pubkey)
            return [list]
        }
        #expect(!used && settings.dmRelays.isEmpty)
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
