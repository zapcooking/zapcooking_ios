import Foundation
import Observation

/// Changes to the people or note lists that are signed and not on a relay yet, and lists the
/// member deleted. One of these per kind of list; everything is kept per account and per list
/// (`d` tag), and is gone when the account logs out.
///
/// A change is kept until a relay the list is published to has it. Before it's sent again, the
/// published list is read: a version from another device wins, and the member is told.
@Observable
@MainActor
final class ListChanges {
    struct Waiting: Codable, Equatable {
        /// The signed event. The same one is sent every time.
        var json: String
        var id: String
        /// The date of the published version this was made from. 0 when there was none.
        var base: Int
        /// Every version made here since `base`, this one included. A relay may have taken an
        /// earlier one without its answer reaching the app, and that isn't another device.
        var ours: [String]
        var name: String
        var isRemoval: Bool
    }

    private struct State: Codable, Equatable {
        var waiting: [String: Waiting] = [:]
        /// The date of each deletion, also once it's published: a relay may still have the list.
        var removed: [String: Int] = [:]
        /// Lists whose changes gave way to another device's, by `d` tag, with their name. Until the member has read it.
        var overruled: [String: String] = [:]
    }

    @ObservationIgnored private let kind: Int
    @ObservationIgnored private let keyPrefix: String
    @ObservationIgnored let relays: ListRelays

    private var account: String?
    private var state = State()
    private struct Place: Hashable { let pubkey: String, dTag: String }
    private var changing: Set<Place> = []
    private var sending: Set<Place> = []
    @ObservationIgnored private var queue: [Place: [CheckedContinuation<Void, Never>]] = [:]
    /// Made since the app started, and not tried yet.
    @ObservationIgnored private var untried: Set<String> = []

    init(kind: Int, keyPrefix: String, relays: ListRelays) {
        self.kind = kind
        self.keyPrefix = keyPrefix
        self.relays = relays
    }

    // MARK: - What the screens show

    /// The member's change is being signed. A signer app can take a while.
    func isChanging(_ dTag: String) -> Bool { account.map { changing.contains(Place(pubkey: $0, dTag: dTag)) } ?? false }

    /// On this phone and not on a relay. Not while the first try is still going on.
    func isWaiting(_ dTag: String) -> Bool {
        guard let account, let waiting = state.waiting[dTag], !waiting.isRemoval else { return false }
        return !(sending.contains(Place(pubkey: account, dTag: dTag)) && untried.contains(waiting.id))
    }

    /// `isDeleted`: the other device deleted the list, and it isn't there again.
    var overruled: (dTag: String, name: String, isDeleted: Bool)? {
        state.overruled.min { $0.key < $1.key }.map { ($0.key, $0.value, state.removed[$0.key] != nil) }
    }
    func overruledWasRead(_ dTag: String) {
        guard let account else { return }
        update(account) { $0.overruled[dTag] = nil }
    }

    // MARK: - Account

    func open(_ pubkey: String) {
        account = pubkey
        state = stored(pubkey)
    }

    /// Still the open account, and still logged in: a signer app may answer after a logout.
    func isOpen(_ pubkey: String) -> Bool { account == pubkey && relays.isLoggedIn(pubkey) }

    private func key(_ pubkey: String) -> String { "\(keyPrefix)_changes_\(pubkey)" }

    private func stored(_ pubkey: String) -> State {
        UserDefaults.standard.data(forKey: key(pubkey)).flatMap { try? JSONDecoder().decode(State.self, from: $0) } ?? State()
    }

    /// Always starts from what is stored, so an answer that comes after a logout brings nothing
    /// back, and one that comes after an account switch counts for its own account.
    private func update(_ pubkey: String, _ change: (inout State) -> Void) {
        var new = stored(pubkey)
        let old = new
        change(&new)
        if new != old, relays.isLoggedIn(pubkey) {
            if new == State() {
                UserDefaults.standard.removeObject(forKey: key(pubkey))
            } else if let data = try? JSONEncoder().encode(new) {
                UserDefaults.standard.set(data, forKey: key(pubkey))
            }
        }
        if account == pubkey { state = new }
    }

    // MARK: - One change at a time per list. Two accounts may have one with the same tag.

    func begin(_ dTag: String, of pubkey: String) async {
        let place = Place(pubkey: pubkey, dTag: dTag)
        if changing.insert(place).inserted { return }
        await withCheckedContinuation { queue[place, default: []].append($0) }
    }

    func end(_ dTag: String, of pubkey: String) {
        let place = Place(pubkey: pubkey, dTag: dTag)
        if var rest = queue[place], !rest.isEmpty {
            let next = rest.removeFirst()
            queue[place] = rest
            next.resume()
        } else {
            changing.remove(place)
        }
    }

    var tagsBeingChanged: Set<String> { Set(changing.filter { $0.pubkey == account }.map(\.dTag)) }

    // MARK: - Keeping

    func hasWaiting(_ dTag: String) -> Bool { state.waiting[dTag] != nil }
    var waitingTags: [String] { state.waiting.keys.sorted() }
    func removedAt(_ dTag: String) -> Int? { state.removed[dTag] }

    /// Later than every version known here: relays keep only one of two with the same date.
    func date(after known: [Int?], for dTag: String) -> Int {
        max(NostrClock.now(), ((known + [state.removed[dTag]]).compactMap { $0 }.max() ?? 0) + 1)
    }

    /// A signed version, before it's sent. `base`: see `Waiting`.
    func keep(_ event: NostrEvent, dTag: String, name: String, base: Int, isRemoval: Bool = false) {
        update(event.pubkey) { state in
            let earlier = state.waiting[dTag]
            state.waiting[dTag] = Waiting(
                json: event.toJSON(), id: event.id, base: earlier?.base ?? base,
                ours: (earlier?.ours ?? []) + [event.id], name: name, isRemoval: isRemoval
            )
            state.removed[dTag] = isRemoval ? event.createdAt : nil
            // Nothing left to tell about it, and the alert would name another device.
            if isRemoval { state.overruled[dTag] = nil }
        }
        untried.insert(event.id)
    }

    /// Nil: the list is there again.
    func setRemoved(_ date: Int?, _ dTag: String, of pubkey: String) {
        guard state.removed[dTag] != date else { return }
        update(pubkey) { $0.removed[dTag] = date }
    }

    // MARK: - Sending

    /// Sends what is waiting for this list. `take` shows another device's version instead of ours,
    /// and returns false when it can't be read yet: then ours stays, and isn't sent.
    func deliver(_ dTag: String, for pubkey: String, to targets: [String], take: (NostrEvent) async -> Bool) async {
        let place = Place(pubkey: pubkey, dTag: dTag)
        guard isOpen(pubkey), sending.insert(place).inserted else { return }
        defer { sending.remove(place) }
        var tried: String?
        // Another change may have been made meanwhile.
        while isOpen(pubkey), let mine = state.waiting[dTag], mine.id != tried {
            tried = mine.id
            await deliver(mine, dTag, for: pubkey, to: targets, take: take)
            untried.remove(mine.id)
        }
    }

    private func deliver(_ mine: Waiting, _ dTag: String, for pubkey: String, to targets: [String], take: (NostrEvent) async -> Bool) async {
        guard let event = NostrEvent.fromJSON(mine.json) else { return update(pubkey) { $0.waiting[dTag] = nil } }
        // The first version made from a published one goes out at once.
        if !untried.contains(mine.id) || mine.ours != [mine.id] {
            let filter = NostrFilter(kinds: [kind], authors: [pubkey], dTags: [dTag])
            async let own = relays.fetch(targets, filter, true)
            async let others = relays.fetch(RelayDefaults.indexers, filter, true)
            let (found, more) = await (own, others)
            guard isOpen(pubkey), state.waiting[dTag]?.id == mine.id else { return }
            let newest = (found.events + more.events)
                .filter { $0.kind == kind && $0.pubkey == pubkey && ListChanges.dTag(of: $0) == dTag && $0.hasValidSignature() }
                .max { $0.createdAt < $1.createdAt }
            if let newest, newest.id == mine.id { return arrived(event, dTag) }
            if let newest, newest.createdAt > mine.base, !mine.ours.contains(newest.id) {
                guard await take(newest), isOpen(pubkey) else { return }
                return update(pubkey) {
                    $0.waiting[dTag] = nil
                    // Deleted on both: the member has what they wanted.
                    if !mine.isRemoval || !ListChanges.isRemoval(newest) { $0.overruled[dTag] = mine.name }
                }
            }
            // One that didn't answer may be gone for good. None: no way to tell.
            guard found.anyAnswered else { return }
        }
        if await relays.publish(event, targets) { arrived(event, dTag) }
    }

    /// A relay has this version. A newer one made here is now based on it.
    private func arrived(_ event: NostrEvent, _ dTag: String) {
        update(event.pubkey) { state in
            guard var waiting = state.waiting[dTag] else { return }
            if waiting.id == event.id { state.waiting[dTag] = nil; return }
            guard let at = waiting.ours.firstIndex(of: event.id) else { return }
            waiting.ours.removeFirst(at + 1)
            waiting.base = event.createdAt
            state.waiting[dTag] = waiting
        }
    }

    // MARK: - Events

    nonisolated static func dTag(of event: NostrEvent) -> String? {
        event.tags.first { $0.count >= 2 && $0[0] == "d" }?[1]
    }

    /// How this app deletes a list: an empty version without a title takes its place. With any other
    /// tag it isn't one: another app's list may hold something this one doesn't show.
    nonisolated static func isRemoval(_ event: NostrEvent) -> Bool {
        event.content.isEmpty && event.tags.allSatisfy { ["d", "client"].contains($0.first) }
    }
}
