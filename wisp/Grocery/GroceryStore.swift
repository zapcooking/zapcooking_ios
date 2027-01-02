import Foundation
import Observation

/// What grocery lists need from the rest of the app, replaceable in tests.
struct GroceryEnvironment {
    /// Nil when the lookup of the cook's relays got no answer.
    var relays: (_ pubkey: String) async -> PlannerRelays?
    var reader: GroceryRelayReader
    /// Returns the relays that accepted the event.
    var publish: (_ event: NostrEvent, _ relays: [String]) async -> [String]
    var crypto: GroceryCrypto
    var deviceCopy: (_ pubkey: String) -> GroceryDeviceCopy
    var keepDeviceCopy: (_ copy: GroceryDeviceCopy, _ pubkey: String) -> Void
    var silentRelays: (_ pubkey: String) -> PlannerSilentRelays
    /// Is this account still saved on the device?
    var isSignedIn: (_ pubkey: String) -> Bool
    /// Does its signer have to ask the cook?
    var isRemote: (Keypair) -> Bool
    /// Network-corrected seconds, for dating events.
    var now: () -> Int
    var clock: PlannerClock

    static var live: GroceryEnvironment {
        let planner = PlannerEnvironment.live
        return GroceryEnvironment(
            relays: planner.relays,
            reader: GroceryRelayReader(),
            publish: planner.publish,
            crypto: .signer,
            deviceCopy: { GroceryDeviceCopy.load($0) },
            keepDeviceCopy: { $0.save($1) },
            silentRelays: planner.silentRelays,
            isSignedIn: planner.isSignedIn,
            isRemote: { $0.isRemote },
            now: planner.now,
            clock: planner.clock
        )
    }
}

/// One account's grocery lists. It belongs to that account for good: switching makes a
/// new one (`GrocerySession`), and everything here reads, signs and saves as `keypair`,
/// whichever account is active by then.
///
/// Port of Android `GroceryRepository.kt`. The rules:
/// - Only a complete read says there are no lists, and a missing list is never taken for
///   a deleted one.
/// - Only an edit by the cook starts a save. Loading never does, except to try again.
/// - A save reads the list again first, puts the cook's changes on top of a newer
///   version, and checks once more after signing.
/// - Saved or deleted means a relay accepted it.
///
/// Changes that aren't saved are only in memory for now. Keeping them on the phone is a
/// later PR, and `FeatureFlags.groceryListsEnabled` stays off until then.
@Observable
@MainActor
final class GroceryStore {

    static let saveDelay: TimeInterval = 2

    let keypair: Keypair
    var pubkey: String { keypair.pubkey }

    /// As the cook sees them, unsaved changes included. Last changed first.
    private(set) var lists: [GroceryList] = []
    private(set) var lockedLists: [GroceryLockedList] = []
    private(set) var isLoading = false
    /// By list id.
    private(set) var notices: [String: GroceryNotice] = [:]
    /// Lists with changes that are being saved.
    private(set) var saving: Set<String> = []
    private(set) var deleting: Set<String> = []
    /// Why the last delete stopped, until the cook has read it.
    private(set) var deleteStopped: GroceryDeleteStopped?

    /// Nil until a read has finished. Then, whether it was complete.
    private var lastReadComplete: Bool?

    var tab: GroceryTabState {
        if !lists.isEmpty || !lockedLists.isEmpty { return .lists(incomplete: lastReadComplete == false) }
        guard !isLoading, let lastReadComplete else { return .loading }
        return lastReadComplete ? .empty : .notLoaded
    }

    func list(_ id: String) -> GroceryList? { lists.first { WebText.same($0.id, id) } }

    /// The last save failed, so its changes are only here.
    func isUnsaved(_ id: String) -> Bool { notices[id]?.why != nil }

    /// Something still has to be sent.
    var hasUnsaved: Bool { states.values.contains { $0.isDirty || $0.deletion != nil } }

    /// What's known about one list.
    private final class ListState {
        /// On screen. Nil when it's locked, or not unlocked yet.
        var mine: GroceryList?
        var isLocked = false
        /// The version `mine` is built on, and what it held. The cook's changes are the difference.
        var shown = GroceryVersion.none
        var base: GroceryList?
        /// The newest version received or published, even if it's locked.
        var newest: NostrEvent?
        /// Saves sent, oldest first. One can reach a relay even when it looked like it failed.
        var sent: [SentGroceryList] = []
        /// Edits made here, how many relays have, and how many the last try included.
        var edits = 0, savedEdits = 0, triedEdits = 0
        /// Date of the deletion the cook kept it after.
        var keptAfter = 0
        /// Removed here but kept, until the save that says so is done.
        var keptItems: [String] = []
        /// Goes up when a version from somewhere else is taken in.
        var merges = 0
        /// The cook tapped Try again.
        var tapped = false
        /// The cook did something, so the signer may be asked to unlock a newer version.
        var mayAsk = false
        /// The signer refused to sign, so it isn't asked again until the cook taps Try again
        /// or edits the list. Finding something else wrong doesn't change that.
        var refused = false
        var notDeleted: GroceryNotDeleted?
        var save: Task<Void, Never>?
        var deletion: Task<Void, Never>?

        var isDirty: Bool { edits > savedEdits }
        var newestVersion: GroceryVersion { newest.map { GroceryVersion($0) } ?? GroceryVersion.none }
        /// A newer version than the one on screen is known.
        var isBehind: Bool { newestVersion.isNewer(than: shown) }
        func isOurs(_ version: GroceryVersion) -> Bool { sent.contains { $0.version == version } }
    }

    /// What relays have for one list, compared with the version on screen.
    private enum Found {
        case same
        case newer(GroceryList, GroceryVersion)
        case locked
        /// By the cook, and not changed since.
        case deleted
        /// Too few relays answered.
        case unavailable
    }

    @ObservationIgnored private let env: GroceryEnvironment
    @ObservationIgnored private var states: [String: ListState] = [:]
    @ObservationIgnored private var copy: GroceryDeviceCopy
    @ObservationIgnored private var timers: [String: Task<Void, Never>] = [:]
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    /// Goes up with each load, so a replaced one can't finish on the new one's behalf.
    @ObservationIgnored private var currentLoad = 0
    /// What each version said, by event id, so a signer is asked about it once.
    @ObservationIgnored private var opened: [String: GroceryReadResult] = [:]
    /// One at a time, so a load and a save don't both ask about the same one.
    @ObservationIgnored private var unlocking: Task<Void, Never>?
    /// The signer refused to unlock a list. The rest wait for Try again.
    @ObservationIgnored private var signerStopped = false
    @ObservationIgnored private var ended = false

    init(keypair: Keypair, env: GroceryEnvironment? = nil) {
        let env = env ?? .live
        self.keypair = keypair
        self.env = env
        copy = env.deviceCopy(keypair.pubkey)
    }

    /// False once the account is signed out or removed. Checked after every wait.
    private var isActive: Bool { !ended && env.isSignedIn(pubkey) }

    private func isCurrent(_ id: String, _ state: ListState) -> Bool { isActive && states[id] === state }

    // MARK: - What's on screen

    private func show() {
        lists = states.values.compactMap(\.mine).sorted { ($0.updatedAt, $1.id) > ($1.updatedAt, $0.id) }
        lockedLists = states.filter { $0.value.mine == nil && $0.value.isLocked }
            .map { GroceryLockedList(id: $0.key, date: $0.value.newestVersion.date) }
            .sorted { ($0.date, $1.id) > ($1.date, $0.id) }
        saving = Set(states.filter { $0.value.save != nil }.keys)
        deleting = Set(states.filter { $0.value.deletion != nil }.keys)
    }

    private func stateOf(_ id: String) -> ListState {
        if let state = states[id] { return state }
        let state = ListState()
        states[id] = state
        return state
    }

    private func saw(_ id: String, _ event: NostrEvent) {
        let state = stateOf(id)
        if GroceryVersion(event).isNewer(than: state.newestVersion) { state.newest = event }
    }

    /// Forget everything about a list that's no longer here.
    private func forget(_ id: String) {
        timers.removeValue(forKey: id)?.cancel()
        states[id] = nil
        notices[id] = nil
        show()
    }

    /// The list was deleted, and not changed or kept since.
    private func isDeleted(_ id: String, _ state: ListState) -> Bool {
        guard let date = copy.deletedAt[id] else { return false }
        return date > state.keptAfter && date >= max(state.shown.date, state.newestVersion.date)
    }

    // MARK: - Loading

    /// Show what's on the device, then read every list from relays. A load that's already
    /// running is waited for. Unsaved changes are tried again afterwards.
    func load() async { await load(first: nil, again: false) }

    /// The cook tapped Try again in the tab, or on the locked list `id`: the signer may be
    /// asked again, about that one first.
    func retryLoad(_ id: String? = nil) async { await load(first: id, again: true) }

    private func load(first: String?, again: Bool) async {
        guard isActive else { return }
        if !again, let loadTask {
            await loadTask.value
            return
        }
        if again { signerStopped = false }
        currentLoad += 1
        let load = currentLoad
        isLoading = true
        // Everything it asks relays for is this account's, also after a switch.
        let task = RelayRequest.$account.withValue(pubkey) {
            Task {
                await self.runLoad(load, first: first)
                guard load == self.currentLoad else { return }
                self.loadTask = nil
                self.isLoading = false
                self.saveUnsaved()
            }
        }
        loadTask = task
        await task.value
    }

    private func runLoad(_ load: Int, first: String?) async {
        async let reading = readRelays()
        if lastReadComplete == nil {
            for (id, event) in copy.records { saw(id, event) }
            guard await unlockAll(load, first: first) else { return }
        }
        let read = await reading
        guard isActive, load == currentLoad else { return }

        for (id, date) in read.deletedAt { copy.delete(id, at: date) }
        for (id, event) in read.newest where !copy.isDeleted(id, at: event.createdAt) {
            saw(id, event)
            copy.keep(event)
        }
        env.keepDeviceCopy(copy, pubkey)
        for (id, state) in states where isDeleted(id, state) {
            if !state.isDirty {
                // A delete under way takes it off the screen itself.
                if state.deletion == nil { forget(id) }
            } else if state.save == nil, state.deletion == nil {
                // What happens next is the cook's choice. A save under way asks them itself.
                _ = take(.deleted, id, state)
            }
        }
        guard await unlockAll(load, first: first) else { return }
        lastReadComplete = read.complete
    }

    private func readRelays() async -> (newest: [String: NostrEvent], deletedAt: [String: Int], complete: Bool) {
        guard let relays = await env.relays(pubkey), isActive else { return ([:], [:], false) }
        let read = await env.reader.readAll(author: pubkey, relays: relays)
        guard isActive else { return ([:], [:], false) }
        // One relay can have missed a deletion that another has. Those that didn't answer
        // just now won't either.
        let ids = Set(read.newest.keys).union(states.keys).union(copy.records.keys)
        let deletedAt = await env.reader.deletions(of: ids.sorted(), author: pubkey, relays: PlannerRelays(
            own: relays.own.filter(read.answering.contains), extra: relays.extra.filter(read.answering.contains)
        ))
        return (read.newest, deletedAt, read.complete)
    }

    /// Unlock and show the newest version of each list, newest first. False when this load
    /// has been replaced.
    private func unlockAll(_ load: Int, first: String?) async -> Bool {
        let ids = states.filter { $0.value.newest != nil }
            .sorted { ($0.key == first ? 1 : 0, $0.value.newestVersion.date) > ($1.key == first ? 1 : 0, $1.value.newestVersion.date) }
            .map(\.key)
        for id in ids {
            guard let event = states[id]?.newest, !copy.isDeleted(id, at: event.createdAt) else { continue }
            let list = await unlock(event, ask: false)
            guard isActive, load == currentLoad else { return false }
            showLoaded(id, event, list)
        }
        return true
    }

    /// Put one loaded version on screen, unless what's there is newer. `list` is nil when
    /// it's locked.
    private func showLoaded(_ id: String, _ event: NostrEvent, _ list: GroceryList?) {
        // It may have been deleted while the load waited for the signer.
        guard let state = states[id], !copy.isDeleted(id, at: event.createdAt) else { return }
        let version = GroceryVersion(event)
        let isNewer = version.isNewer(than: state.shown)
        if state.isDirty {
            // The cook's changes go on top of a newer one. A save under way does that itself.
            guard isNewer, state.save == nil else { return }
            _ = take(list.map { Found.newer($0, version) } ?? Found.locked, id, state)
            // It already had every change made here, so no save will follow.
            if !state.isDirty { finish(id, state) }
            return
        }
        guard isNewer || (state.mine == nil && version == state.shown) else { return }
        if let list {
            if isNewer, state.base != nil, !state.isOurs(version) { state.merges += 1 }
            state.shown = version
            state.base = list
            state.mine = list
        } else {
            state.mine = nil
        }
        state.isLocked = list == nil
        show()
    }

    /// Nil when it can't be unlocked or read. `ask`: the cook did something about this
    /// list, so the signer may be asked although it refused before.
    private func unlock(_ event: NostrEvent, ask: Bool) async -> GroceryList? {
        while opened[event.id] == nil, let other = unlocking { await other.value }
        if opened[event.id] == nil, isActive, ask || !signerStopped {
            let task = Task {
                defer { self.unlocking = nil }
                do {
                    self.opened[event.id] = try await GroceryEvents.open(event, keypair: self.keypair, crypto: self.env.crypto)
                } catch {
                    self.signerStopped = true
                }
            }
            unlocking = task
            await task.value
        }
        guard case .open(let list)? = opened[event.id] else { return nil }
        return list
    }

    // MARK: - Editing

    /// A new list with everything in it, saved at once. Nil when the account is gone.
    @discardableResult
    func create(title: String, recipeLinks: [String] = [], items: [GroceryItem] = []) -> String? {
        guard isActive else { return nil }
        let list = GroceryList(title: title, recipeLinks: recipeLinks, items: items, now: env.now())
        let state = stateOf(list.id)
        state.mine = list
        state.edits = 1
        startSave(list.id)
        return list.id
    }

    // These return false, and change nothing, when the list can't be edited: it's locked,
    // being deleted, or not here.

    @discardableResult
    func rename(_ id: String, to title: String) -> Bool { edit(id) { GroceryMutations.rename($0, to: title) } }

    @discardableResult
    func setNotes(_ id: String, to notes: String) -> Bool { edit(id) { GroceryMutations.setNotes($0, to: notes) } }

    /// The items, and links to the recipes they're from, in one save.
    @discardableResult
    func add(_ items: [GroceryItem], recipeLinks: [String] = [], to id: String) -> Bool {
        edit(id) { list in
            GroceryMutations.add(items, to: recipeLinks.reduce(list) { GroceryMutations.addRecipeLink($1, to: $0) })
        }
    }

    @discardableResult
    func editItem(_ itemId: String, in id: String, name: String, quantity: String, category: String) -> Bool {
        edit(id) { GroceryMutations.edit(itemId, in: $0, name: name, quantity: quantity, category: category) }
    }

    @discardableResult
    func setChecked(_ itemId: String, in id: String, to checked: Bool) -> Bool {
        edit(id) { GroceryMutations.setChecked(itemId, in: $0, to: checked) }
    }

    /// Also Clear checked: pass the items that were checked on screen.
    @discardableResult
    func removeItems(_ itemIds: [String], from id: String) -> Bool {
        edit(id) { GroceryMutations.remove(itemIds, from: $0) }
    }

    private func edit(_ id: String, _ change: (GroceryList) -> GroceryList) -> Bool {
        guard isActive, let state = states[id], state.deletion == nil, let list = state.mine else { return false }
        let changed = change(list)
        // By the bytes that would be saved: `==` would drop an edit from one way of writing `é` to the other.
        if GroceryCombine.sameJSON(changed.json, list.json) { return true }
        state.mine = changed
        state.edits += 1
        state.refused = false
        state.mayAsk = true
        if notices[id]?.kept.isEmpty == false { notices[id] = nil }
        show()
        scheduleSave(id)
        return true
    }

    /// The cook has read which items were kept.
    func dismissKept(_ id: String) {
        if notices[id]?.kept.isEmpty == false { notices[id] = nil }
    }

    func dismissDeleteStopped() { deleteStopped = nil }

    // MARK: - Taking in a newer version

    private func stop(_ id: String, _ state: ListState, _ why: GroceryNotSaved) {
        if why == .refused { state.refused = true }
        notices[id] = GroceryNotice(why: why)
    }

    /// Take in what relays have now. False when the cook's changes can't go on top of it,
    /// and so can't be saved: the notice says why.
    private func take(_ found: Found, _ id: String, _ state: ListState) -> Bool {
        switch found {
        case .unavailable:
            stop(id, state, .unconfirmed)
            return false
        case .locked:
            stop(id, state, .locked)
            return false
        case .deleted:
            stop(id, state, .deleted)
            return false
        case .same:
            break
        case .newer(let list, let version):
            if version.isNewer(than: state.shown), let mine = state.mine {
                let base = GroceryCombine.base(for: list, eventId: version.id, confirmed: state.base, sent: state.sent)
                let combined = GroceryCombine.combine(base: base, mine: mine, newer: list)
                state.keptItems += combined.kept
                state.shown = version
                state.base = list
                state.mine = combined.list
                if !state.isOurs(version) { state.merges += 1 }
                if !combined.changed { state.savedEdits = state.edits }
                show()
            }
        }
        // It has been unlocked, or has turned up again. If the signer refused before that, the
        // changes still wait for the cook.
        if let why = notices[id]?.why, why == .locked || why == .deleted {
            notices[id] = state.refused ? GroceryNotice(why: .refused) : nil
        }
        return true
    }

    /// Everything here is saved. Say which removed items are back.
    private func finish(_ id: String, _ state: ListState) {
        let kept = Set(state.keptItems.map(WebText.key))
        let names = (state.mine?.items ?? []).filter { kept.contains(WebText.key($0.id)) }.map(\.name)
        state.keptItems = []
        state.refused = false
        state.tapped = false
        notices[id] = names.isEmpty ? nil : GroceryNotice(kept: names)
        show()
    }

    /// Ask the cook's relays for the newest version of a list. `tapped`: they tapped Try
    /// again, so a relay that was silent last time no longer stops this.
    private func check(_ id: String, _ state: ListState, tapped: Bool, ask: Bool) async -> Found {
        // Made here and never sent, so no relay can have it.
        if state.newest == nil, state.shown == GroceryVersion.none, state.sent.isEmpty { return .same }
        guard let relays = await env.relays(pubkey), isCurrent(id, state) else { return .unavailable }
        let read = await env.reader.check(id, author: pubkey, relays: relays)
        guard isCurrent(id, state), env.silentRelays(pubkey).goOn(
            GroceryEvents.dTagPrefix + id, enough: read.complete, silent: read.silent, tapped: tapped
        ) else { return .unavailable }

        if let date = read.deletedAt { copy.delete(id, at: date) }
        if let event = read.newest, !copy.isDeleted(id, at: event.createdAt) {
            saw(id, event)
            copy.keep(event)
        }
        env.keepDeviceCopy(copy, pubkey)
        if isDeleted(id, state) { return .deleted }
        guard state.isBehind, let newest = state.newest else { return .same }
        let list = await unlock(newest, ask: ask)
        guard isCurrent(id, state) else { return .unavailable }
        return list.map { Found.newer($0, GroceryVersion(newest)) } ?? Found.locked
    }

    // MARK: - Saving

    private func scheduleSave(_ id: String) {
        timers.removeValue(forKey: id)?.cancel()
        // A save that's running picks up new edits.
        guard states[id]?.save == nil else { return }
        timers[id] = Task { [weak self, env] in
            guard (try? await env.clock.sleep(Self.saveDelay)) != nil, !Task.isCancelled else { return }
            self?.startSave(id)
        }
    }

    /// The only place a list is saved, one save at a time for each.
    private func startSave(_ id: String) {
        timers.removeValue(forKey: id)?.cancel()
        guard isActive, let state = states[id], state.isDirty, state.save == nil, state.deletion == nil else { return }
        // A save can outlast a switch. Everything it asks relays for is still this account's.
        state.save = RelayRequest.$account.withValue(pubkey) {
            Task {
                await self.save(id, state)
                state.save = nil
                guard self.isCurrent(id, state) else { return }
                if self.notices[id]?.signingAgain == true { self.notices[id] = nil }
                self.show()
                // It stopped, but the cook did something meanwhile.
                if state.isDirty, state.edits > state.triedEdits || state.tapped {
                    state.refused = false
                    self.scheduleSave(id)
                }
            }
        }
        show()
    }

    private func save(_ id: String, _ state: ListState) async {
        /// Also false when the cook deletes the list meanwhile.
        func goesOn() -> Bool { isCurrent(id, state) && state.deletion == nil }

        var found: Found?
        var changedMeanwhile = 0
        while goesOn() {
            state.triedEdits = state.edits
            let tapped = state.tapped, ask = state.mayAsk
            state.tapped = false
            state.mayAsk = false

            let first: Found
            if let known = found { first = known } else { first = await check(id, state, tapped: tapped, ask: ask) }
            found = nil
            guard goesOn(), take(first, id, state) else { return }
            // Everything changed here was already there.
            guard state.isDirty, let mine = state.mine else { return finish(id, state) }

            let edits = state.edits
            state.triedEdits = edits
            let list = stamped(mine, state)
            let event: NostrEvent
            do {
                event = try await GroceryEvents.make(list, keypair: keypair, crypto: env.crypto) {
                    if !goesOn() { throw CancellationError() }
                }
            } catch {
                if goesOn() { stop(id, state, .refused) }
                return
            }
            // Never publish something another account signed.
            guard event.pubkey == pubkey else { return stop(id, state, .refused) }

            guard let relays = await env.relays(pubkey) else {
                if goesOn() { stop(id, state, .unconfirmed) }
                return
            }
            // A signer can take minutes, and it may have been saved somewhere else since.
            // Nothing else is waited for between this and sending it.
            let second = await check(id, state, tapped: tapped, ask: ask)
            guard goesOn() else { return }
            if notices[id]?.signingAgain == true { notices[id] = nil }
            switch second {
            case .same where !state.isBehind:
                break
            case .same, .newer:
                // Drop what was signed and start from the newer one, but only once.
                changedMeanwhile += 1
                if changedMeanwhile == 2 { return stop(id, state, .changed) }
                if case .newer = second {
                    found = second
                    if env.isRemote(keypair) { notices[id] = GroceryNotice(signingAgain: true) }
                }
                continue
            case .locked, .deleted, .unavailable:
                _ = take(second, id, state)
                return
            }

            let version = GroceryVersion(event)
            let sent = SentGroceryList(version: version, list: list, confirmed: state.base, earlier: state.sent)
            state.sent = (state.sent + [sent]).suffix(SentGroceryList.kept)
            opened[event.id] = .open(list)
            let accepted = await env.publish(event, relays.own)
            guard isCurrent(id, state) else { return }
            guard !accepted.isEmpty else { return stop(id, state, .unconfirmed) }

            saw(id, event)
            copy.keep(event)
            env.keepDeviceCopy(copy, pubkey)
            state.savedEdits = edits
            state.shown = version
            state.base = list
            changedMeanwhile = 0
            // The saved date, but never over an edit made while this was saving.
            if !state.isDirty {
                state.mine = list
                // Asking the relays again now could fail, and say a saved list isn't saved.
                return finish(id, state)
            }
        }
    }

    /// Dated later than every version found, sent or deleted, so relays keep this one.
    private func stamped(_ list: GroceryList, _ state: ListState) -> GroceryList {
        let last = [
            state.base?.updatedAt ?? 0, state.shown.date, state.newestVersion.date, state.keptAfter,
            state.sent.map(\.version.date).max() ?? 0,
        ].max() ?? 0
        return list.setting(["updatedAt": .int(Int64(last))]).stampedForPublish(now: env.now())
    }

    /// Try again to save what's unsaved. Not if the signer already said no to it.
    private func saveUnsaved() {
        for (id, state) in states where state.isDirty && !state.refused { startSave(id) }
    }

    /// The cook tapped Try again on a list whose changes weren't saved.
    func retrySave(_ id: String) {
        guard let state = states[id] else { return }
        state.tapped = true
        state.mayAsk = true
        state.refused = false
        startSave(id)
    }

    /// Save a list that was deleted somewhere else, as it is here.
    func keepDeleted(_ id: String) {
        guard let state = states[id] else { return }
        state.keptAfter = max(state.keptAfter, copy.deletedAt[id] ?? 0)
        // A newer version that was deleted too, such as a locked one, no longer counts.
        if state.newestVersion.date <= state.keptAfter { state.newest = nil }
        retrySave(id)
    }

    /// Take a list that was deleted somewhere else off this phone, with its unsaved
    /// changes. Publishes nothing.
    func removeDeleted(_ id: String) async {
        guard let state = states[id] else { return }
        // A check may be under way, and find it isn't deleted after all.
        while let save = state.save { await save.value }
        if isCurrent(id, state), notices[id]?.why == .deleted { forget(id) }
    }

    // MARK: - Deleting

    /// The cook confirmed deleting a list: the version that's on screen right now. The
    /// list can't be edited until this ends. `deleteStopped` says why when it's still there.
    func delete(_ id: String) {
        guard isActive, let state = states[id], state.deletion == nil, let title = state.mine?.title else { return }
        // An edit waiting to be saved would bring it back.
        timers.removeValue(forKey: id)?.cancel()
        deleteStopped = nil
        let merges = state.merges
        state.deletion = RelayRequest.$account.withValue(pubkey) {
            Task {
                while let save = state.save { await save.value }
                let why = await self.delete(id, state, merges: merges)
                state.deletion = nil
                state.notDeleted = why
                guard self.isActive else { return }
                self.show()
                guard let why, self.isCurrent(id, state) else { return }
                self.deleteStopped = GroceryDeleteStopped(listId: id, title: state.mine?.title ?? title, why: why)
                // Still here, so its changes still need saving.
                if state.isDirty, !state.refused { self.scheduleSave(id) }
            }
        }
        show()
    }

    /// Nil when it's gone. `merges`: how many versions from elsewhere had been taken in
    /// when the cook confirmed.
    private func delete(_ id: String, _ state: ListState, merges: Int) async -> GroceryNotDeleted? {
        let tapped = state.notDeleted == .unchecked || state.notDeleted == .locked

        /// Why it can't be deleted now, if anything.
        func blocked() async -> GroceryNotDeleted? {
            switch await check(id, state, tapped: tapped, ask: true) {
            case .unavailable: return .unchecked
            case .locked: return .locked
            case .newer(let list, let version) where !state.isOurs(version):
                // Show the cook what they'd be deleting.
                if let newest = state.newest { showLoaded(id, newest, list) }
                return .changed
            case .newer, .deleted, .same: return state.merges == merges ? nil : .changed
            }
        }

        if let why = await blocked() { return why }
        guard isCurrent(id, state) else { return nil }
        // Dated as the version the cook confirmed, not now: relays delete every version up
        // to this date. A save of our own can have reached one even if it looked like it failed.
        let date = max(state.shown.date, state.sent.map(\.version.date).max() ?? 0)
        if date == 0 {
            // Never sent, so there's nothing to delete anywhere else.
            forget(id)
            return nil
        }
        guard let deletion = try? await GroceryEvents.makeDeletion(
            listId: id, eventId: state.shown.id.isEmpty ? nil : state.shown.id, createdAt: date,
            keypair: keypair, crypto: env.crypto
        ), deletion.pubkey == pubkey else { return .refused }
        guard let relays = await env.relays(pubkey) else { return .unchecked }
        // One may have arrived while the signer was waiting for the cook.
        if let why = await blocked() { return why }
        guard isCurrent(id, state) else { return nil }
        if state.newestVersion.date > date { return .changed }

        let accepted = await env.publish(deletion, relays.own)
        guard isCurrent(id, state) else { return nil }
        guard !accepted.isEmpty else { return .unconfirmed }
        // Remembered, or a relay that missed it would bring the list back.
        copy.delete(id, at: date)
        env.keepDeviceCopy(copy, pubkey)
        forget(id)
        return nil
    }

    // MARK: - The app and accounts

    /// Save everything pending now, without the delay, and wait for it. Leaves out lists
    /// whose save the signer refused.
    func flush() async {
        saveUnsaved()
        for state in states.values {
            await state.save?.value
            await state.deletion?.value
        }
    }

    /// Back in the app: read again, and try again to save what's unsaved. Not if the signer
    /// refused: the cook may be coming back from the signer app, where they just did that.
    func resume() async { await load() }

    /// The account was signed out or removed. Nothing more is sent or stored.
    func end() {
        ended = true
        timers.values.forEach { $0.cancel() }
        loadTask?.cancel()
        for state in states.values {
            state.save?.cancel()
            state.deletion?.cancel()
        }
        timers = [:]
        states = [:]
        notices = [:]
        deleteStopped = nil
        isLoading = false
        show()
    }
}
