import Foundation
@testable import wisp

/// Time that only moves when a test moves it.
@MainActor
final class TestClock {
    private(set) var time: TimeInterval = 1000
    private var sleepers: [(id: Int, until: TimeInterval, wake: CheckedContinuation<Void, Error>)] = []
    private var nextId = 0

    var clock: PlannerClock {
        let now: () -> TimeInterval = { self.time }
        let sleep: (TimeInterval) async throws -> Void = { seconds in try await self.sleep(seconds) }
        return PlannerClock(now: now, sleep: sleep)
    }

    func sleep(_ seconds: TimeInterval) async throws {
        nextId += 1
        let id = nextId, until = time + seconds
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (wake: CheckedContinuation<Void, Error>) in
                if Task.isCancelled {
                    wake.resume(throwing: CancellationError())
                } else {
                    sleepers.append((id: id, until: until, wake: wake))
                }
            }
        } onCancel: {
            Task { @MainActor in self.cancel(id) }
        }
    }

    private func cancel(_ id: Int) {
        guard let i = sleepers.firstIndex(where: { $0.id == id }) else { return }
        sleepers.remove(at: i).wake.resume(throwing: CancellationError())
    }

    private func settle() async { for _ in 0..<40 { await Task.yield() } }

    func run(_ seconds: TimeInterval) async {
        let end = time + seconds
        await settle()
        while let next = sleepers.map(\.until).min(), next <= end {
            time = max(time, next)
            wakeDue()
            await settle()
        }
        time = end
    }

    /// Runs until `done`, or gives up after `limit` seconds of test time.
    @discardableResult
    func run(until done: () -> Bool, limit: TimeInterval = 120) async -> Bool {
        let end = time + limit
        var idle = 0
        while true {
            await settle()
            if done() { return true }
            if let next = sleepers.map(\.until).min() {
                guard next <= end else { return false }
                time = max(time, next)
                wakeDue()
                idle = 0
            } else {
                idle += 1
                if idle > 200 { return false }
                try? await Task.sleep(for: .milliseconds(1))
            }
        }
    }

    /// Runs `work` to the end, moving time along as it needs.
    @discardableResult
    func finish<T>(_ work: @escaping @MainActor () async -> T) async -> T? {
        var result: T?
        let task = Task { @MainActor in result = await work() }
        await run(until: { result != nil })
        if result == nil { task.cancel() }
        return result
    }

    private func wakeDue() {
        let due = sleepers.filter { $0.until <= time }
        sleepers.removeAll { $0.until <= time }
        for sleeper in due { sleeper.wake.resume() }
    }
}

@MainActor
final class FakeRelay {
    enum Reading {
        case answers
        /// Connected, sends nothing.
        case silent
        /// Sends its records, then stalls.
        case stalls
        case down
        case refuses
        case wantsLogin
        case answersTwice
        case answersAfter(TimeInterval)
    }
    enum Saving { case accepts, rejects, keepsButNeverAnswers }

    let url: String
    var reading: Reading
    var saving: Saving = .accepts
    var records: [NostrEvent] = []
    var readCount = 0
    var publishCount = 0

    init(_ url: String, _ reading: Reading) {
        self.url = url
        self.reading = reading
    }
}

/// Fake relays, devices and signers around the real reader and store. Keys are
/// generated, encryption and signatures are real, and nothing touches the network.
@MainActor
final class PlannerWorld {
    enum Step { case encrypt, sign, publish, decrypt }

    let time = TestClock()
    var relays: [String: FakeRelay] = [:]
    /// Nil: the lookup of the cook's relays got no answer.
    var writeRelays: [String]?
    var signedIn: Set<String> = []
    var device: [String: [String: NostrEvent]] = [:]
    /// What each account has waiting on the phone, as it's stored but not encrypted.
    var kept: [String: Data] = [:]
    var keptCantBeRead = false
    var now = 1_789_000_000
    var signerRefuses = false
    /// Kept for as long as the app would run.
    private var silentRelays: [String: PlannerSilentRelays] = [:]
    /// Runs just before each step, while the app waits for it.
    var before: (Step) async -> Void = { _ in }

    private(set) var requests: [(relays: [String], filter: NostrFilter)] = []
    /// The account each request was made for.
    private(set) var requestAccounts: [String?] = []
    private(set) var published: [NostrEvent] = []
    /// Counted as soon as the app asks. Cancelling doesn't reliably stop a real
    /// publish that has started, so `published` alone would hide one sent too late.
    private(set) var publishAttempts = 0
    private(set) var decrypted: [String] = []
    private(set) var signerRequests = 0

    /// No relay list: the defaults count.
    init(defaults: FakeRelay.Reading = .answers) {
        writeRelays = []
        for url in RelayDefaults.defaults { relays[url] = FakeRelay(url, defaults) }
    }

    /// The cook's own relays. The defaults are down unless added here.
    init(own: [FakeRelay]) {
        writeRelays = own.map(\.url)
        for url in RelayDefaults.defaults { relays[url] = FakeRelay(url, .down) }
        for relay in own { relays[relay.url] = relay }
    }

    func account() throws -> Keypair {
        let priv = Schnorr.randomPrivkey()
        let keypair = Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: priv)))
        signedIn.insert(keypair.pubkey)
        return keypair
    }

    func store(_ keypair: Keypair, week: String = PlannerWorld.week) -> PlannerStore {
        PlannerStore(keypair: keypair, env: environment, weekId: week)
    }

    nonisolated static let week = "2026-W50"

    /// A saved week, made the way another device would.
    func record(
        _ keypair: Keypair, _ week: String = PlannerWorld.week, at createdAt: Int, updatedAt: Int? = nil,
        _ edits: PlannerEdit..., change: (inout MealPlanJSON.Object) -> Void = { _ in }
    ) async throws -> NostrEvent {
        var json = edits.reduce(MealPlanSchema.empty(weekId: week, now: createdAt)) { $1.apply(to: $0) }.json
        json["updatedAt"] = .int(Int64(updatedAt ?? createdAt))
        change(&json)
        return try await raw(keypair, week, at: createdAt, MealPlanSchema.serialize(MealPlan(json: json)))
    }

    func raw(_ keypair: Keypair, _ week: String = PlannerWorld.week, at createdAt: Int, _ plaintext: String) async throws -> NostrEvent {
        let content = try await MealPlanCrypto.signer.encrypt(keypair, plaintext)
        return try await MealPlanCrypto.signer.sign(keypair, MealPlanEvents.tags(for: week), content, createdAt)
    }

    func put(_ event: NostrEvent, on urls: [String]? = nil) {
        for url in urls ?? (writeRelays?.isEmpty == false ? writeRelays! : RelayDefaults.defaults) {
            relays[url]?.records.append(event)
        }
    }

    func plan(_ event: NostrEvent, _ keypair: Keypair) async throws -> MealPlan? {
        guard let week = MealPlanEvents.weekId(of: event),
              case .ok(let plan) = try await MealPlanEvents.open(event, weekId: week, keypair: keypair) else { return nil }
        return plan
    }

    private var subscriptions: [String: [String]] = [:]

    var environment: PlannerEnvironment {
        PlannerEnvironment(
            relays: { [self] _ in writeRelays.map { PlannerRelays(writeRelays: $0) } },
            reader: PlannerRelayReader(transport: transport, clock: time.clock),
            publish: { [self] event, urls in
                publishAttempts += 1
                await before(.publish)
                if Task.isCancelled { return [] }
                published.append(event)
                var accepted: [String] = []
                for relay in urls.compactMap({ relays[$0] }) {
                    relay.publishCount += 1
                    if case .down = relay.reading { continue }
                    if relay.saving != .rejects { relay.records.append(event) }
                    if relay.saving == .accepts { accepted.append(relay.url) }
                }
                return accepted
            },
            crypto: MealPlanCrypto(
                encrypt: { [self] keypair, text in
                    signerRequests += 1
                    await before(.encrypt)
                    if signerRefuses { throw MealPlanCrypto.SignerRefused() }
                    return try await MealPlanCrypto.signer.encrypt(keypair, text)
                },
                decrypt: { [self] keypair, payload in
                    decrypted.append(payload)
                    await before(.decrypt)
                    if signerRefuses { throw MealPlanCrypto.SignerRefused() }
                    return try await MealPlanCrypto.signer.decrypt(keypair, payload)
                },
                sign: { [self] keypair, tags, content, createdAt in
                    await before(.sign)
                    return try await MealPlanCrypto.signer.sign(keypair, tags, content, createdAt)
                }
            ),
            deviceCopies: { [self] in device[$0] ?? [:] },
            keepDeviceCopy: { [self] event in
                guard let week = MealPlanEvents.weekId(of: event) else { return }
                if PlannerLogic.isNewer(event, than: device[event.pubkey]?[week]) {
                    device[event.pubkey, default: [:]][week] = event
                }
            },
            unsent: { [self] pubkey in
                if keptCantBeRead { throw MealPlanUnsent.Unreadable() }
                return kept[pubkey].map(MealPlanUnsent.decode) ?? [:]
            },
            keepUnsent: { [self] weeks, pubkey in kept[pubkey] = weeks.isEmpty ? nil : MealPlanUnsent.encode(weeks) },
            silentRelays: { [self] pubkey in
                let known = silentRelays[pubkey] ?? PlannerSilentRelays()
                silentRelays[pubkey] = known
                return known
            },
            isSignedIn: { [self] in signedIn.contains($0) },
            now: { [self] in now },
            clock: time.clock
        )
    }

    var transport: PlannerRelayTransport {
        PlannerRelayTransport(
            subscribe: { [self] subId, urls, filter, sink in
                requests.append((urls, filter))
                requestAccounts.append(RelayRequest.account)
                subscriptions[subId] = urls
                for relay in urls.compactMap({ relays[$0] }) {
                    relay.readCount += 1
                    let matching = relay.records.filter { event in
                        event.kind == filter.kinds?.first && filter.dTags?.contains { ["d", $0] == event.tags.first } == true
                    }
                    @MainActor func send() { for event in matching { sink.onEvent(event, relay.url) } }
                    switch relay.reading {
                    case .answers: send(); sink.onEose(relay.url)
                    case .answersTwice: send(); sink.onEose(relay.url); sink.onEose(relay.url)
                    case .stalls: send()
                    case .refuses: sink.onClosed(relay.url, "blocked: not allowed")
                    case .wantsLogin: sink.onAuth(relay.url)
                    case .silent, .down: break
                    case .answersAfter(let seconds):
                        Task {
                            try? await time.sleep(seconds)
                            send()
                            sink.onEose(relay.url)
                        }
                    }
                }
            },
            connected: { [self] subId in
                Set((subscriptions[subId] ?? []).filter { url in
                    if case .down? = relays[url]?.reading { return false }
                    return relays[url] != nil
                })
            },
            unsubscribe: { [self] in subscriptions[$0] = nil }
        )
    }
}

/// Short names for edits used across the planner tests.
extension PlannerEdit {
    static func text(_ day: MealPlanDayKey, _ slot: MealSlotKey, _ text: String) -> PlannerEdit {
        .setSlot(day, slot, PlannerMutations.textSlot(text))
    }
}

extension MealPlan {
    func text(_ day: MealPlanDayKey, _ slot: MealSlotKey) -> String? { self.slot(day, slot)?["text"]?.stringValue }
}
