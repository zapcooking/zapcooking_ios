import Foundation
import Observation

/// Why a week has changes that aren't saved.
nonisolated enum PlannerUnsaved: Equatable {
    /// Waiting for the cook to stop editing, or saving now.
    case saving
    /// The last try failed. Retried on a tap, the next edit, a refresh, or return
    /// to the app.
    case failed
    /// The signer app refused or didn't answer. Waits for the cook, so it isn't
    /// asked again and again.
    case signerRefused
    /// The same meal or note was changed somewhere else too. Waits for the cook to
    /// choose (`PlannerStore.conflicts`).
    case conflict
    /// The newest version from another device can't be used here: it can't be read, or a
    /// newer app made it. The changes are kept, and tried again as after `failed`.
    case blocked
}

/// Meals and notes that were changed both here and somewhere else.
nonisolated struct PlannerConflict: Equatable {
    /// In the order they're on screen.
    let spots: [PlannerSpot]
    /// Which version the week shows meanwhile.
    var showingOther = false
}

/// What the planner needs from the rest of the app, replaceable in tests.
struct PlannerEnvironment {
    /// Nil when the lookup of the cook's relays got no answer.
    var relays: (_ pubkey: String) async -> PlannerRelays?
    var reader: PlannerRelayReader
    /// Returns the relays that accepted the event.
    var publish: (_ event: NostrEvent, _ relays: [String]) async -> [String]
    var crypto: MealPlanCrypto
    var deviceCopies: (_ pubkey: String) -> [String: NostrEvent]
    var keepDeviceCopy: (NostrEvent) -> Void
    /// Changes an earlier run of the app couldn't send. Throws when they can't be
    /// read right now.
    var unsent: (_ pubkey: String) throws -> [String: MealPlanUnsent.Week]
    /// Replaces them. Empty removes them.
    var keepUnsent: (_ weeks: [String: MealPlanUnsent.Week], _ pubkey: String) -> Void
    var silentRelays: (_ pubkey: String) -> PlannerSilentRelays
    /// Is this account still saved on the device?
    var isSignedIn: (_ pubkey: String) -> Bool
    /// Network-corrected seconds, for dating events.
    var now: () -> Int
    var clock: PlannerClock

    static var live: PlannerEnvironment {
        PlannerEnvironment(
            relays: { pubkey in
                switch await RelayListRepository.shared.lookUpWriteRelays(pubkey) {
                case .found(let urls): return PlannerRelays(writeRelays: urls)
                case .noList: return PlannerRelays(writeRelays: [])
                case .failed: return nil
                }
            },
            reader: PlannerRelayReader(),
            publish: { await RelayPool.publish(event: $0, to: $1, timeout: 8) },
            crypto: .signer,
            deviceCopies: { MealPlanDeviceCopy.load($0) },
            keepDeviceCopy: { MealPlanDeviceCopy.keep($0) },
            unsent: { try MealPlanUnsent.load($0) },
            keepUnsent: { MealPlanUnsent.save($0, for: $1) },
            silentRelays: { PlannerSilentRelays.of($0) },
            isSignedIn: { NostrKey.accounts().contains($0) },
            now: { NostrClock.now() },
            clock: .live
        )
    }
}

/// One account's meal planner. It belongs to that account for good: switching makes
/// a new one (`PlannerSession`), and everything here reads, signs and saves as
/// `keypair`, whichever account is active by then.
///
/// Ported from Android `PlannerViewModel.kt` and `PlannerRepository.kt`, with these
/// differences:
/// - A week that wasn't fully read is `.notConfirmed`, never empty, and can't be
///   edited.
/// - Unsaved changes are kept as edits. Every save reads the week again and applies
///   them to the newest version, so changes made on web or Android survive. If the
///   same meal was changed there too, the cook chooses.
/// - Saved means a relay accepted it. Until then the edits are also kept on the phone,
///   and sent after a restart.
@Observable
@MainActor
final class PlannerStore {

    static let saveDelay: TimeInterval = 2
    /// Enough to recognize a late save, without growing while relays keep refusing.
    private static let sentLimit = 20

    let keypair: Keypair
    var pubkey: String { keypair.pubkey }

    private(set) var currentWeekId: String
    /// Each week as the cook sees it, unsaved changes included.
    private(set) var weeks: [String: PlannerWeekState] = [:]
    /// Weeks with changes that aren't saved yet.
    private(set) var unsaved: [String: PlannerUnsaved] = [:]
    /// Blocked weeks (`PlannerUnsaved.blocked`) whose notice the cook hasn't closed.
    private(set) var droppedChange: Set<String> = []
    /// Weeks where the cook has to choose a version before anything is saved.
    private(set) var conflicts: [String: PlannerConflict] = [:]
    /// Weeks that are shown, but whose last refresh failed.
    private(set) var refreshFailed: Set<String> = []
    /// Plan with Cheffy, while it's open. Kept here so a preview survives leaving the
    /// tab to look at a recipe, and never outlives the account.
    var cheffy: CheffyPlanModel?

    private struct Pending {
        let id: Int
        let edit: PlannerEdit
    }

    /// A version from another device that the cook has to choose about.
    private struct Newer {
        let event: NostrEvent
        let plan: MealPlan
    }

    /// A version from another device that can't be used here, and how it's shown.
    private struct Blocker {
        let event: NostrEvent
        let state: PlannerWeekState
    }

    private enum SaveResult {
        /// `through`: the last edit it includes.
        case saved(MealPlan, NostrEvent?, through: Int)
        case conflict(Newer, [PlannerSpot])
        /// The newest version can't be used here.
        case blocked(Blocker)
        case failed(PlannerUnsaved)
    }

    @ObservationIgnored private let env: PlannerEnvironment
    /// Each week without unsaved changes, and the record it came from.
    @ObservationIgnored private var saved: [String: PlannerWeekState] = [:]
    @ObservationIgnored private var records: [String: NostrEvent] = [:]
    @ObservationIgnored private var edits: [String: [Pending]] = [:]
    @ObservationIgnored private var lastEditId = 0
    @ObservationIgnored private var newer: [String: Newer] = [:]
    /// Shown in place of the week with its changes. Not kept on the phone: after a restart
    /// the next save finds it again.
    @ObservationIgnored private var blockers: [String: Blocker] = [:]
    /// Saves of each week that no relay confirmed.
    @ObservationIgnored private var sent: [String: [MealPlanUnsent.Sent]] = [:]
    /// True once what an earlier run left behind was read.
    @ObservationIgnored private var restored = false
    @ObservationIgnored private var lastDate: [String: Int] = [:]
    @ObservationIgnored private var fetching: Set<String> = []
    @ObservationIgnored private var timers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var saves: [String: Task<Void, Never>] = [:]
    /// One decryption per record and session, because a signer app may ask the cook
    /// each time. Nil means the signer refused.
    @ObservationIgnored private var opened: [String: Task<MealPlanPayloadResult?, Never>] = [:]
    /// The record the signer refused to open, per week.
    @ObservationIgnored private var refused: [String: String] = [:]
    @ObservationIgnored private var ended = false

    init(keypair: Keypair, env: PlannerEnvironment? = nil, weekId: String = MealPlanWeek.currentWeekId()) {
        self.keypair = keypair
        self.env = env ?? .live
        currentWeekId = weekId
    }

    /// False once the account is signed out or removed. Checked after every wait.
    private var isActive: Bool { !ended && env.isSignedIn(pubkey) }

    var hasUnsaved: Bool { !edits.isEmpty }

    // MARK: - Loading

    /// Load the visible week and both neighbours. Skips weeks already loaded.
    func load() async {
        await load(PlannerLogic.neighborhood(of: currentWeekId), force: false)
    }

    /// Save pending changes, then read the visible weeks again.
    func refresh() async {
        await flush()
        await load(PlannerLogic.neighborhood(of: currentWeekId), force: true)
    }

    func goToWeek(_ weekId: String) async {
        guard MealPlanWeek.isValid(weekId) else { return }
        currentWeekId = weekId
        await load()
    }

    /// The cook tapped Try again.
    func retry(_ weekId: String) async {
        allowSigner(weekId)
        if conflicts[weekId] != nil { return }
        if edits[weekId] != nil {
            startSave(weekId, tapped: true)
            await saves[weekId]?.value
        } else {
            await load([weekId], force: true)
        }
    }

    /// The cook has read that their last change to this week wasn't saved. It's still kept.
    func dismissDropped(_ weekId: String) { droppedChange.remove(weekId) }

    private func load(_ weekIds: [String], force: Bool) async {
        guard isActive else { return }
        if !restored {
            guard restore() else {
                // An edit now could replace the ones that can't be read.
                for week in weekIds where saved[week] == nil { weeks[week] = .notConfirmed(nil) }
                return
            }
            startSaves()
        }
        let loaded = saved.filter { if case .notConfirmed = $0.value { return false } else { return true } }
        let targets = PlannerLogic.fetchTargets(
            weekIds, loaded: Set(loaded.keys), dirty: Set(edits.keys), force: force
        ).filter { force || !fetching.contains($0) }
        guard !targets.isEmpty else { return }

        fetching.formUnion(targets)
        defer { fetching.subtract(targets) }
        // A plan that can only be read stays on screen meanwhile.
        for week in targets where !isEditable(week) && weeks[week]?.plan == nil { weeks[week] = .loading }

        let reads = await RelayRequest.$account.withValue(pubkey) { () -> [String: PlannerWeekRead] in
            guard let relays = await env.relays(pubkey), isActive else { return [:] }
            return await env.reader.read(weeks: targets, author: pubkey, relays: relays, everyRelay: false)
        }
        guard isActive else { return }
        for (week, read) in reads { keepDeviceCopy(week, read) }

        // The visible week first: each one may need the cook's approval.
        for week in targets.filter({ $0 == currentWeekId }) + targets.filter({ $0 != currentWeekId }) {
            await take(reads[week] ?? .nothing, for: week)
            guard isActive else { return }
        }
    }

    private func isEditable(_ week: String) -> Bool {
        switch saved[week] {
        case .empty, .loaded: return true
        default: return false
        }
    }

    private func take(_ read: PlannerWeekRead, for week: String) async {
        let newest = newestRecord(week, read.events)
        let confirmed = read.confirms(newest)
        // Saving checks relays first, so a week already shown can stay as it is.
        if !confirmed, isEditable(week) {
            refreshFailed.insert(week)
            return
        }
        var state: PlannerWeekState
        if let newest {
            switch await open(newest, for: week) {
            case .ok(let plan)?: state = confirmed ? .loaded(plan) : .notConfirmed(plan)
            case .decryptFailed(let error)?: state = .decryptFailed(error)
            case nil: state = .decryptFailed("The signer didn't unlock it")
            }
        } else {
            state = confirmed ? .empty(MealPlanSchema.empty(weekId: week, now: env.now())) : .notConfirmed(nil)
        }
        // An edit or a save may have happened meanwhile. Saving reads the week again.
        guard isActive, edits[week] == nil, newestRecord(week, read.events)?.id == newest?.id else { return }
        saved[week] = state
        records[week] = newest
        refreshFailed.remove(week)
        show(week)
    }

    /// The newest of what was just read, what's on the device and what's in memory.
    /// `skippingUnconfirmed` leaves out this phone's own unconfirmed saves.
    private func newestRecord(_ week: String, _ events: [NostrEvent], skippingUnconfirmed: Bool = false) -> NostrEvent? {
        let known = events + [env.deviceCopies(pubkey)[week], records[week]].compactMap { $0 }
        return PlannerLogic.newest(skippingUnconfirmed ? known.filter { unconfirmedSave(week, $0) == nil } : known)
    }

    /// The plan in `event`, if it's a save from this phone that wasn't confirmed.
    private func unconfirmedSave(_ week: String, _ event: NostrEvent) -> MealPlan? {
        sent[week]?.first { $0.id == event.id }.map { MealPlan(json: $0.plan) }
    }

    /// Never an unconfirmed save from this phone: it could take the place of another
    /// device's version that the cook hasn't seen yet. Its changes are kept as edits.
    private func keepDeviceCopy(_ week: String, _ read: PlannerWeekRead) {
        if let event = PlannerLogic.newest(read.events.filter { unconfirmedSave(week, $0) == nil }) {
            env.keepDeviceCopy(event)
        }
    }

    private func open(_ event: NostrEvent, for week: String) async -> MealPlanPayloadResult? {
        let task = opened[event.id] ?? Task { [env, keypair] in
            do {
                return try await MealPlanEvents.open(event, weekId: week, keypair: keypair, crypto: env.crypto)
            } catch {
                return nil
            }
        }
        opened[event.id] = task
        let result = await task.value
        if result == nil { refused[week] = event.id }
        return result
    }

    /// The cook did something, so the signer may be asked again.
    private func allowSigner(_ week: String) {
        if let id = refused.removeValue(forKey: week) { opened[id] = nil }
    }

    private func show(_ week: String) {
        guard let state = saved[week] else { return }
        let pending = edits[week] ?? []
        if let blocker = blockers[week] {
            weeks[week] = blocker.state
        } else if let conflict = conflicts[week], let newer = newer[week] {
            // Each choice as it would leave the week, with what's kept from both.
            let shown = pending.filter { !conflict.showingOther || !conflict.spots.contains($0.edit.spot) }
            weeks[week] = .loaded(shown.reduce(newer.plan) { $1.edit.apply(to: $0) })
        } else if !pending.isEmpty, let plan = state.plan {
            weeks[week] = .loaded(pending.reduce(plan) { $1.edit.apply(to: $0) })
        } else {
            weeks[week] = state
        }
    }

    // MARK: - Unsent changes

    /// Send what an earlier run of the app couldn't, without opening the planner.
    func sendUnsent() async {
        guard isActive, restore() else { return }
        await flush()
    }

    /// Puts back what an earlier run left behind. False if it can't be read yet.
    private func restore() -> Bool {
        if restored { return true }
        guard let kept = try? env.unsent(pubkey) else { return false }
        restored = true
        for (week, item) in kept where MealPlanWeek.isValid(week) {
            let plan = MealPlan(json: item.base)
            saved[week] = item.record == nil ? .empty(plan) : .loaded(plan)
            records[week] = item.record.flatMap(NostrEvent.fromJSON)
            edits[week] = item.edits.map { edit in
                lastEditId += 1
                return Pending(id: lastEditId, edit: edit)
            }
            sent[week] = item.sent
            lastDate[week] = item.sent.map(\.createdAt).max()
            unsaved[week] = item.signerRefused ? .signerRefused : .failed
            if let found = item.newer, let event = NostrEvent.fromJSON(found.record) {
                let plan = MealPlan(json: found.plan)
                let asks = PlannerCombine.asks(outcomes(week, base: MealPlan(json: item.base), newer: plan))
                if !asks.isEmpty { ask(week, about: asks, in: Newer(event: event, plan: plan)) }
            }
            show(week)
        }
        return true
    }

    /// Call after every change to `edits`, to what they were made on, or to `sent`.
    private func keepUnsent() {
        guard isActive, restored else { return }
        var weeks: [String: MealPlanUnsent.Week] = [:]
        for (week, pending) in edits {
            guard let base = saved[week]?.plan else { continue }
            weeks[week] = MealPlanUnsent.Week(
                base: base.json, record: records[week]?.toJSON(), edits: pending.map(\.edit),
                sent: sent[week] ?? [], signerRefused: unsaved[week] == .signerRefused,
                newer: newer[week].map { MealPlanUnsent.Newer(record: $0.event.toJSON(), plan: $0.plan.json) }
            )
        }
        env.keepUnsent(weeks, pubkey)
    }

    // MARK: - Choosing a version

    private func ask(_ week: String, about spots: [PlannerSpot], in version: Newer) {
        newer[week] = version
        conflicts[week] = PlannerConflict(spots: spots)
        unsaved[week] = .conflict
    }

    private func outcomes(_ week: String, base: MealPlan, newer: MealPlan) -> [PlannerSpot: PlannerCombine.Outcome] {
        PlannerCombine.outcomes(
            base: base, edits: (edits[week] ?? []).map(\.edit), newer: newer,
            sent: (sent[week] ?? []).map { MealPlan(json: $0.plan) }
        )
    }

    func showOther(_ week: String, _ other: Bool) {
        conflicts[week]?.showingOther = other
        show(week)
    }

    /// Keep the cook's version of what both sides changed.
    func keepMine(_ week: String) async { await choose(week, dropping: []) }

    /// Use the other device's version of what both sides changed. The cook's other
    /// changes are still saved.
    func useOther(_ week: String) async { await choose(week, dropping: conflicts[week]?.spots ?? []) }

    private func choose(_ week: String, dropping spots: [PlannerSpot]) async {
        guard isActive, conflicts[week] != nil, let newer = newer.removeValue(forKey: week) else { return }
        conflicts[week] = nil
        // From here on, the edits are changes to that version. If yet another one turns
        // up, it's compared with this.
        saved[week] = .loaded(newer.plan)
        records[week] = newer.event
        edits[week]?.removeAll { spots.contains($0.edit.spot) }
        allowSigner(week)
        if edits[week]?.isEmpty == true, !mayBeReplaced(newer.event, by: newer.plan, week) {
            clearEdits(week)
        } else {
            unsaved[week] = .saving
        }
        keepUnsent()
        show(week)
        startSave(week)
        await saves[week]?.value
    }

    /// An unconfirmed save from this phone, dated after `newest`, would replace it if it
    /// reached a relay after all. If it holds anything but `plan`, `plan` has to be saved
    /// again with a later date.
    private func mayBeReplaced(_ newest: NostrEvent?, by plan: MealPlan, _ week: String) -> Bool {
        (sent[week] ?? []).contains {
            $0.createdAt > newest?.createdAt ?? 0 && !PlannerCombine.sameContent(MealPlan(json: $0.plan), plan)
        }
    }

    private func clearEdits(_ week: String) {
        edits[week] = nil
        sent[week] = nil
        unsaved[week] = nil
        conflicts[week] = nil
        newer[week] = nil
        unblock(week)
    }

    private func unblock(_ week: String) {
        blockers[week] = nil
        droppedChange.remove(week)
    }

    // MARK: - Editing

    /// False while the cook has to choose a version first.
    func canEdit(_ week: String) -> Bool { weeks[week]?.canMutate == true && conflicts[week] == nil }

    /// Returns false, and changes nothing, when the week can't be edited or the
    /// edits make no difference. Several edits at once are one save.
    @discardableResult
    func edit(_ week: String, _ changes: PlannerEdit...) -> Bool { edit(week, changes) }

    @discardableResult
    func edit(_ week: String, _ changes: [PlannerEdit]) -> Bool {
        guard isActive, canEdit(week), let plan = weeks[week]?.plan,
              changes.reduce(plan, { $1.apply(to: $0) }) != plan else { return false }
        for change in changes {
            lastEditId += 1
            edits[week, default: []].append(Pending(id: lastEditId, edit: change))
        }
        allowSigner(week)
        droppedChange.remove(week)
        unsaved[week] = .saving
        keepUnsent()
        show(week)
        scheduleSave(week)
        return true
    }

    private func scheduleSave(_ week: String) {
        timers[week]?.cancel()
        timers[week] = nil
        // A save that's running picks up new edits when it finishes.
        guard saves[week] == nil else { return }
        timers[week] = Task { [weak self, env] in
            guard (try? await env.clock.sleep(Self.saveDelay)) != nil, !Task.isCancelled else { return }
            self?.startSave(week)
        }
    }

    // MARK: - Saving

    /// Save everything pending now, without the delay, and wait for it. Leaves out
    /// weeks waiting on the signer or on a choice.
    func flush() async {
        startSaves()
        for task in saves.values { await task.value }
    }

    /// Like `flush`, on the cook's tap: also weeks whose signer said no.
    func saveAll() async {
        guard isActive, restore() else { return }
        for week in edits.keys {
            allowSigner(week)
            startSave(week, tapped: true)
        }
        for task in saves.values { await task.value }
    }

    private func startSaves() {
        for week in edits.keys where unsaved[week] != .signerRefused { startSave(week) }
    }

    /// Back in the app: try again where that may help.
    func resume() async {
        await flush()
        await load()
    }

    /// The account was signed out or removed. Nothing more is sent or stored. What's
    /// kept on the phone goes with the account (`NostrKey.deleteAccount`).
    func end() {
        ended = true
        cheffy?.close()
        timers.values.forEach { $0.cancel() }
        saves.values.forEach { $0.cancel() }
        timers.removeAll()
        edits.removeAll()
        sent.removeAll()
        unsaved.removeAll()
        conflicts.removeAll()
        newer.removeAll()
        blockers.removeAll()
        droppedChange.removeAll()
    }

    /// `tapped`: the cook tapped Try again, so a relay that was silent last time no
    /// longer stops the save.
    private func startSave(_ week: String, tapped: Bool = false) {
        timers[week]?.cancel()
        timers[week] = nil
        guard isActive, saves[week] == nil, edits[week] != nil, conflicts[week] == nil else { return }
        // A save can outlast a switch. Everything it asks relays for is still this account's.
        saves[week] = RelayRequest.$account.withValue(pubkey) {
            Task { await self.runSave(week, tapped: tapped) }
        }
    }

    /// The only place a week is saved, one save at a time.
    private func runSave(_ week: String, tapped: Bool) async {
        defer { saves[week] = nil }
        var tapped = tapped
        while isActive, edits[week] != nil {
            let started = lastEdit(week)
            let wasTapped = tapped
            unsaved[week] = .saving
            let result = await save(week, tapped: tapped)
            tapped = false
            guard isActive else { return }
            switch result {
            case .saved(let plan, let record, let last):
                saved[week] = record == nil ? .empty(plan) : .loaded(plan)
                records[week] = record
                // Keep edits made while this one was saving: they're next.
                let later = (edits[week] ?? []).filter { $0.id > last }
                clearEdits(week)
                if !later.isEmpty {
                    edits[week] = later
                    unsaved[week] = .saving
                }
                refreshFailed.remove(week)
            case .conflict(let version, let spots):
                ask(week, about: spots, in: version)
                // With that version: it may be gone from relays by the time the app is
                // opened again.
                keepUnsent()
                show(week)
                return
            case .blocked(let blocker):
                // The changes stay, with what they were made on. Forgetting them would also
                // forget this phone's unconfirmed saves, and one of those could then take
                // the place of the version that can't be used.
                if wasTapped || blockers[week]?.event.id != blocker.event.id { droppedChange.insert(week) }
                blockers[week] = blocker
                unsaved[week] = .blocked
                keepUnsent()
                show(week)
                if lastEdit(week) == started { return }
                continue
            case .failed(let reason):
                unsaved[week] = reason
                keepUnsent()
                show(week)
                // One more try only if the cook made another edit meanwhile.
                if lastEdit(week) == started { return }
                continue
            }
            keepUnsent()
            show(week)
        }
    }

    private func save(_ week: String, tapped: Bool) async -> SaveResult {
        guard let relays = await env.relays(pubkey), isActive else { return .failed(.failed) }
        let reads = await env.reader.read(weeks: [week], author: pubkey, relays: relays, everyRelay: true)
        guard isActive, let read = reads[week] else { return .failed(.failed) }
        keepDeviceCopy(week, read)

        let newest = newestRecord(week, read.events)
        // A save from this phone may have arrived without its answer. It can hide a version
        // from another device that it doesn't include, so the edits, which are all still
        // here, go on top of that version instead.
        let version = newestRecord(week, read.events, skippingUnconfirmed: true)
        guard env.silentRelays(pubkey).goOn(
            week, enough: read.confirms(newest, skipping: read.silent), silent: read.silent, tapped: tapped
        ), var base = saved[week]?.plan else { return .failed(.failed) }

        if let version, version.id != records[week]?.id {
            let result = await open(version, for: week)
            guard isActive else { return .failed(.failed) }
            guard let result else { return .failed(.signerRefused) }
            switch result {
            case .decryptFailed(let error):
                return .blocked(Blocker(event: version, state: .decryptFailed(error)))
            case .ok(let plan):
                if plan.isReadOnly {
                    return .blocked(Blocker(event: version, state: .loaded(plan)))
                }
                unblock(week)
                let outcomes = self.outcomes(week, base: base, newer: plan)
                let restores = PlannerCombine.restores(
                    base: base, edits: (edits[week] ?? []).map(\.edit), newer: plan,
                    late: (sent[week] ?? []).filter { $0.createdAt > records[week]?.createdAt ?? 0 }
                        .map { MealPlan(json: $0.plan) }
                )
                // Before asking about the rest, so both versions show it and neither
                // choice brings back what lost to the newer version.
                edits[week]?.removeAll { outcomes[$0.edit.spot] == .newer }
                let last = lastEdit(week)
                edits[week]?.append(contentsOf: restores.map { Pending(id: last, edit: $0) })
                let asks = PlannerCombine.asks(outcomes)
                guard asks.isEmpty else { return .conflict(Newer(event: version, plan: plan), asks) }
                records[week] = version
                saved[week] = .loaded(plan)
                base = plan
                keepUnsent()
                show(week)
            }
        }

        let last = lastEdit(week)
        let next = (edits[week] ?? []).reduce(base) { $1.edit.apply(to: $0) }
        if next == base, !mayBeReplaced(version, by: next, week) { return .saved(base, version, through: last) }
        // Already there, from an earlier try whose answer never came.
        if let newest, let plan = unconfirmedSave(week, newest), PlannerCombine.sameContent(plan, next),
           !mayBeReplaced(newest, by: next, week) {
            env.keepDeviceCopy(newest)
            opened[newest.id] = Task { .ok(plan) }
            return .saved(plan, newest, through: last)
        }

        let stamped = PlannerMutations.stampForPublish(
            next, now: env.now(), replacing: max(newest?.createdAt ?? 0, lastDate[week] ?? 0)
        )
        let event: NostrEvent
        do {
            event = try await MealPlanEvents.make(stamped, keypair: keypair, crypto: env.crypto) {
                if !isActive { throw CancellationError() }
            }
        } catch {
            return .failed(.signerRefused)
        }
        // Never publish something another account signed.
        guard event.pubkey == pubkey else { return .failed(.signerRefused) }
        lastDate[week] = event.createdAt
        // Before sending: if the answer is lost, or the app is closed meanwhile, this is
        // how it's recognized as the cook's own.
        let unconfirmed = MealPlanUnsent.Sent(id: event.id, createdAt: event.createdAt, plan: stamped.json)
        sent[week] = ((sent[week] ?? []) + [unconfirmed]).suffix(Self.sentLimit)
        keepUnsent()

        let accepted = await env.publish(event, relays.own)
        guard isActive, !accepted.isEmpty else { return .failed(.failed) }
        env.keepDeviceCopy(event)
        opened[event.id] = Task { .ok(stamped) }
        return .saved(stamped, event, through: last)
    }

    /// The id of the week's last edit. When all of them turned out not to be needed,
    /// the last one made at all, so a save covers everything up to now.
    private func lastEdit(_ week: String) -> Int { edits[week]?.last?.id ?? lastEditId }
}

private extension PlannerWeekRead {
    /// No answer at all.
    static let nothing = PlannerWeekRead(events: [], complete: false, foundOnOwn: false, unfinished: [])
}
