import Foundation
import Observation

/// Per-account note (bookmark) lists (NIP-51 kind 30003 "bookmark set").
/// See `PeopleListRepository` for the architectural pattern.
@Observable
@MainActor
final class NoteListRepository {
    static let shared = NoteListRepository()

    private(set) var lists: [NoteList] = [] { didSet { shareWhatIsKept() } }

    @ObservationIgnored private var loadedFor: String?
    @ObservationIgnored private var listUpdatedAt: [String: Int] = [:]
    /// Lists a signer app didn't read when it was asked (by `d` tag). They aren't in `lists`, or only
    /// as an older version.
    @ObservationIgnored private var unansweredLists: Set<String> = [] { didSet { if unansweredLists != oldValue { shareWhatIsKept() } } }

    /// Lists with a newer published version that the app hasn't read yet, and that version's date
    /// (by `d` tag). A signer app can take a minute to answer, or not answer at all. Until it does,
    /// these lists can't be changed. Saved, so a restart doesn't forget it.
    @ObservationIgnored private var unreadVersions: [String: Int] = [:]

    @ObservationIgnored private let relayAccess: ListRelays
    /// What is signed and not on a relay yet, and what the member deleted.
    let changes: ListChanges
    @ObservationIgnored private let kept: KeptPosts

    private static let indexerRelays = RelayDefaults.indexers

    init(relays: ListRelays? = nil, kept: KeptPosts = .shared) {
        relayAccess = relays ?? .live
        changes = ListChanges(kind: Nip51UserLists.kindNoteList, keyPrefix: "note_lists", relays: relays ?? .live)
        self.kept = kept
    }

    // MARK: - Lifecycle

    func bootstrap(keypair: Keypair) async {
        let pubkey = keypair.pubkey
        activate(pubkey: pubkey)

        let relays = topWriteRelays(pubkey: pubkey)
        let events = await relayAccess.fetch(
            relays + Self.indexerRelays,
            NostrFilter(
                kinds: [Nip51UserLists.kindNoteList],
                authors: [pubkey],
                limit: 200
            ),
            false
        ).events

        // Newest version per list only, and only if newer than what we hold:
        // each private list costs a decrypt, which for a remote signer is a
        // round-trip to the signer app.
        var newest: [String: NostrEvent] = [:]
        for event in events {
            guard let d = event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] else { continue }
            // Compared with what waits before that is sent, below.
            if changes.hasWaiting(d) { continue }
            if let have = newest[d], have.createdAt >= event.createdAt { continue }
            newest[d] = event
        }
        guard loadedFor == pubkey else { return }
        markUnread(Array(newest.values), pubkey: pubkey)
        for (d, event) in newest {
            guard isNews(event, for: d) else { continue }
            await ingest(event, keypair: keypair, persist: true)
        }
        await rereadKeptTexts(keypair: keypair)
        await sendWaiting(keypair: keypair)
    }

    /// Sends changes again that no relay has yet, unless another device was first. When the app
    /// starts, and when Lists opens.
    func sendWaiting(keypair: Keypair) async {
        guard loadedFor == keypair.pubkey else { return }
        let sends = changes.waitingTags.map { dTag in Task { await deliver(dTag, keypair: keypair) } }
        for send in sends { await send.value }
    }

    private func deliver(_ dTag: String, keypair: Keypair) async {
        await changes.deliver(dTag, for: keypair.pubkey, to: topWriteRelays(pubkey: keypair.pubkey)) {
            await take($0, dTag, keypair: keypair)
        }
        if loadedFor == keypair.pubkey, forgetSettledVersions() { save(pubkey: keypair.pubkey) }
    }

    /// A newer version was seen, no relay had it any more, and a later one from here took its place.
    private func forgetSettledVersions() -> Bool {
        let settled = unreadVersions.filter { dTag, unread in
            !changes.hasWaiting(dTag) && list(dTag: dTag)?.mayHaveLostPrivatePart == false && listUpdatedAt[dTag].map { $0 >= unread } == true
        }
        settled.keys.forEach { unreadVersions[$0] = nil }
        return !settled.isEmpty
    }

    /// Another device's version, in place of the change made here. False when it can't be read yet.
    private func take(_ event: NostrEvent, _ dTag: String, keypair: Keypair) async -> Bool {
        unreadVersions[dTag] = max(event.createdAt, unreadVersions[dTag] ?? 0)
        save(pubkey: keypair.pubkey)
        if ListChanges.isRemoval(event) {
            remove(dTag, at: event.createdAt, pubkey: keypair.pubkey)
            return true
        }
        guard let parsed = await Nip51UserLists.parseNoteList(event, keypair: keypair), loadedFor == keypair.pubkey else { return false }
        show(parsed)
        save(pubkey: keypair.pubkey)
        return true
    }

    /// The lists of this account saved on this phone, without asking a relay.
    func activate(pubkey: String) {
        changes.open(pubkey)
        // Logged out and in again: what was here is gone from the phone.
        guard loadedFor != pubkey || UserDefaults.standard.data(forKey: storageKey(pubkey)) == nil else { return }
        unansweredLists = []
        loadFromDefaults(pubkey: pubkey)
        loadedFor = pubkey
        // Ours may have arrived while another account was open.
        if forgetSettledVersions() { save(pubkey: pubkey) }
    }

    /// Posts in a list are saved wherever they came from (`KeptPosts`).
    private func shareWhatIsKept() {
        kept.setNotes(
            Set(lists.flatMap(\.allNotes)),
            hasUnreadList: !unansweredLists.isEmpty || lists.contains(where: \.hasUnreadPrivatePart)
        )
    }

    // MARK: - Lookup

    func list(dTag: String) -> NoteList? {
        lists.first { $0.dTag == dTag }
    }

    /// Fast lookup used by the post action menu to show which lists already
    /// contain a given note.
    func listsContaining(noteId: String) -> [NoteList] {
        let normalized = noteId.lowercased()
        return lists.filter { $0.publicNotes.contains(normalized) || $0.privateNotes.contains(normalized) }
    }

    // MARK: - CRUD

    /// A new list, with one entry if given. Nil and a reason when it wasn't made.
    /// A private reply only goes in the encrypted part.
    @discardableResult
    func createList(
        name: String, with noteId: String? = nil, isPrivate: Bool = false, keypair: Keypair
    ) async -> (list: NoteList?, refusal: ListEditRefusal?) {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return (nil, nil) }
        if loadedFor == nil { activate(pubkey: keypair.pubkey) }

        var publicNotes: [String] = []
        var privateNotes: [String] = []
        if let id = noteId?.lowercased(), Nip51UserLists.isHexId(id) {
            if isPrivate || PrivateInteractionStore.shared.contains(id) { privateNotes.append(id) } else { publicNotes.append(id) }
        }
        // A second time if a list with this name arrives while it's being signed.
        for _ in 0..<2 {
            let dTag = uniqueDTag(forName: trimmed)
            await changes.begin(dTag, of: keypair.pubkey)
            defer { changes.end(dTag, of: keypair.pubkey) }
            let list = NoteList(
                pubkey: keypair.pubkey,
                dTag: dTag,
                name: trimmed,
                publicNotes: publicNotes,
                privateNotes: privateNotes,
                createdAt: changes.date(after: [], for: dTag),
                privatePart: .readable
            )
            guard let event = await sign(list, keypair: keypair) else { return (nil, .notSigned(.create)) }
            guard isStillOpen(keypair) else { return (nil, .notSigned(.create)) }
            guard self.list(dTag: dTag) == nil, unreadVersions[dTag] == nil else { continue }
            // After a deletion that has arrived, relays may have that one, or still the old list.
            keep(list, event, base: changes.removedAt(dTag) ?? 0, keypair: keypair)
            return (list, nil)
        }
        return (nil, .notChecked)
    }

    @discardableResult
    func renameList(dTag: String, newName: String, keypair: Keypair) async -> ListEditRefusal? {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        return await edit(dTag, keypair: keypair) { list in
            list.name = trimmed
            return true
        }
    }

    /// The list goes once its removal is signed.
    @discardableResult
    func deleteList(dTag: String, keypair: Keypair) async -> ListEditRefusal? {
        await changes.begin(dTag, of: keypair.pubkey)
        defer { changes.end(dTag, of: keypair.pubkey) }
        for _ in 0..<2 {
            guard isStillOpen(keypair), let current = list(dTag: dTag) else { return nil }
            let known = [listUpdatedAt[dTag], unreadVersions[dTag]]
            // An empty version takes the list's place, so it also goes from other clients.
            guard let event = try? await Signer.sign(
                keypair: keypair, kind: Nip51UserLists.kindNoteList, tags: [["d", dTag]], content: "",
                createdAt: changes.date(after: known, for: dTag)
            ) else { return .notSigned(.delete) }
            guard isStillOpen(keypair) else { return .notSigned(.delete) }
            guard list(dTag: dTag) == current, known == [listUpdatedAt[dTag], unreadVersions[dTag]] else { continue }
            changes.keep(event, dTag: dTag, name: current.name, base: known.compactMap { $0 }.max() ?? 0, isRemoval: true)
            remove(dTag, at: event.createdAt, pubkey: keypair.pubkey)
            Task { await deliver(dTag, keypair: keypair) }
            return nil
        }
        return .notChecked
    }

    /// Takes a deleted list off the phone.
    private func remove(_ dTag: String, at date: Int, pubkey: String) {
        lists.removeAll { $0.dTag == dTag }
        listUpdatedAt[dTag] = nil
        unreadVersions[dTag] = nil
        unansweredLists.remove(dTag)
        changes.setRemoved(date, dTag, of: pubkey)
        save(pubkey: pubkey)
    }

    @discardableResult
    func addNote(_ id: String, to dTag: String, isPrivate: Bool, keypair: Keypair) async -> ListEditRefusal? {
        let normalized = id.lowercased()
        guard Nip51UserLists.isHexId(normalized) else { return nil }
        return await edit(dTag, keypair: keypair) { list in
            // Remove from both arrays first, then re-insert in target visibility.
            list.publicNotes.removeAll { $0 == normalized }
            list.privateNotes.removeAll { $0 == normalized }
            // A private reply only goes in the encrypted part.
            if isPrivate || PrivateInteractionStore.shared.contains(normalized) {
                list.privateNotes.append(normalized)
            } else {
                list.publicNotes.append(normalized)
            }
            return true
        }
    }

    @discardableResult
    func removeNote(_ id: String, from dTag: String, keypair: Keypair) async -> ListEditRefusal? {
        let normalized = id.lowercased()
        return await edit(dTag, keypair: keypair) { list in
            let before = list.publicNotes.count + list.privateNotes.count
            list.publicNotes.removeAll { $0 == normalized }
            list.privateNotes.removeAll { $0 == normalized }
            return list.publicNotes.count + list.privateNotes.count != before
        }
    }

    @discardableResult
    func setNotePrivacy(_ id: String, in dTag: String, isPrivate: Bool, keypair: Keypair) async -> ListEditRefusal? {
        let normalized = id.lowercased()
        guard isPrivate || !PrivateInteractionStore.shared.contains(normalized) else { return nil }
        return await edit(dTag, keypair: keypair) { list in
            if isPrivate, list.publicNotes.contains(normalized) {
                list.publicNotes.removeAll { $0 == normalized }
                list.privateNotes.append(normalized)
            } else if !isPrivate, list.privateNotes.contains(normalized) {
                list.privateNotes.removeAll { $0 == normalized }
                list.publicNotes.append(normalized)
            } else {
                return false
            }
            return true
        }
    }

    /// Every change to an existing list goes through here. `change` returns false when there is
    /// nothing to change. Returns why the change was refused, or nil.
    private func edit(
        _ dTag: String, keypair: Keypair, _ change: (inout NoteList) -> Bool
    ) async -> ListEditRefusal? {
        guard var asked = list(dTag: dTag), change(&asked) else { return nil }
        await changes.begin(dTag, of: keypair.pubkey)
        defer { changes.end(dTag, of: keypair.pubkey) }
        // A second time, on the newer version, if one arrives while it's being signed.
        for _ in 0..<2 {
            let account = loadedFor
            if needsCheck(dTag) {
                await check(dTag, keypair: keypair)
                guard loadedFor == account, !needsCheck(dTag) else { return .notChecked }
            }
            guard let current = list(dTag: dTag) else { return nil }
            var list = current
            guard change(&list) else { return nil }
            if case .unreadable = list.privatePart, list.privateNotes != current.privateNotes {
                return .privatePartUnreadable
            }
            list.createdAt = changes.date(after: [listUpdatedAt[dTag]], for: dTag)
            list.privatePart = list.privatePart ?? .readable
            // Nothing changes on the phone before it's signed.
            guard let event = await sign(list, keypair: keypair) else { return .notSigned(.edit) }
            guard loadedFor == account, isStillOpen(keypair) else { return .notChecked }
            guard self.list(dTag: dTag) == current, !needsCheck(dTag) else { continue }
            keep(list, event, base: listUpdatedAt[dTag] ?? 0, keypair: keypair)
            return nil
        }
        return .notChecked
    }

    private func isStillOpen(_ keypair: Keypair) -> Bool {
        loadedFor == keypair.pubkey && relayAccess.isLoggedIn(keypair.pubkey)
    }

    /// On the phone and on its way.
    private func keep(_ list: NoteList, _ event: NostrEvent, base: Int, keypair: Keypair) {
        changes.keep(event, dTag: list.dTag, name: list.name, base: base)
        show(list)
        save(pubkey: keypair.pubkey)
        Task { await deliver(list.dTag, keypair: keypair) }
    }

    private func show(_ list: NoteList) {
        if let idx = lists.firstIndex(where: { $0.dTag == list.dTag }) {
            lists[idx] = list
        } else {
            lists.append(list)
        }
        listUpdatedAt[list.dTag] = list.createdAt
        if let unread = unreadVersions[list.dTag], list.createdAt >= unread { unreadVersions[list.dTag] = nil }
        unansweredLists.remove(list.dTag)
        changes.setRemoved(nil, list.dTag, of: list.pubkey)
    }

    // MARK: - What the published list holds

    /// The app may hold less than the published list does, so a change could erase entries.
    private func needsCheck(_ dTag: String) -> Bool {
        unreadVersions[dTag] != nil || list(dTag: dTag)?.mayHaveLostPrivatePart == true
    }

    /// Reads the published list again. Afterwards `needsCheck` is still true if that didn't work out.
    private func check(_ dTag: String, keypair: Keypair) async {
        // What waits was made from an older version than the one that has to be read.
        if changes.hasWaiting(dTag) { return await deliver(dTag, keypair: keypair) }
        let account = loadedFor
        let found = await relayAccess.fetch(
            topWriteRelays(pubkey: keypair.pubkey) + Self.indexerRelays,
            NostrFilter(kinds: [Nip51UserLists.kindNoteList], authors: [keypair.pubkey], dTags: [dTag]),
            true
        )
        guard loadedFor == account else { return }
        let newest = found.events
            .filter { $0.tags.first { $0.count >= 2 && $0[0] == "d" }?[1] == dTag }
            .max { $0.createdAt < $1.createdAt }
        if let newest, isNews(newest, for: dTag) {
            markUnread([newest], pubkey: keypair.pubkey)
            await ingest(newest, keypair: keypair, persist: true)
            return
        }
        // Only an older version, or none. A relay that didn't answer may have a newer one.
        guard found.allAnswered else { return }
        var part = ListPrivatePart.readable
        if let newest {
            guard let parsed = await Nip51UserLists.parseNoteList(newest, keypair: keypair), loadedFor == account else { return }
            part = parsed.privatePart ?? .readable
        }
        // The change saved here never reached the relays. It stays, with the text it left out.
        guard let idx = lists.firstIndex(where: { $0.dTag == dTag }), lists[idx].mayHaveLostPrivatePart else { return }
        lists[idx].privatePart = part
        save(pubkey: keypair.pubkey)
    }

    /// Remembers newer versions before the app starts to read them, all at once: a signer app is
    /// asked about them one by one.
    private func markUnread(_ events: [NostrEvent], pubkey: String) {
        for event in events where event.kind == Nip51UserLists.kindNoteList && event.pubkey == pubkey {
            guard let dTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1], !dTag.isEmpty,
                  isNews(event, for: dTag) else { continue }
            unreadVersions[dTag] = max(event.createdAt, unreadVersions[dTag] ?? 0)
        }
        save(pubkey: pubkey)
    }

    /// Newer than the copy here, or the same version when that copy may have lost its private part.
    private func isNews(_ event: NostrEvent, for dTag: String) -> Bool {
        guard let have = [listUpdatedAt[dTag], changes.removedAt(dTag)].compactMap({ $0 }).max() else { return true }
        return event.createdAt > have || (event.createdAt == have && list(dTag: dTag)?.mayHaveLostPrivatePart == true)
    }

    /// A text this account couldn't read before may be readable now, for example when it was only
    /// being watched and has its key since.
    private func rereadKeptTexts(keypair: Keypair) async {
        guard Signer.canSign(keypair) else { return }
        let account = keypair.pubkey
        guard loadedFor == account else { return }
        for list in lists {
            guard case .unreadable(let text) = list.privatePart, Nip44.isV2Ciphertext(text) else { continue }
            let read = await Nip51UserLists.decodePrivateTags(
                text, keypair: keypair, tagName: "e", validate: { Nip51UserLists.isHexId($0) }
            )
            guard loadedFor == account else { return }
            guard let read, read.part == .readable,
                  let idx = lists.firstIndex(where: { $0.dTag == list.dTag }),
                  lists[idx].privatePart == .unreadable(text) else { continue }
            lists[idx].privatePart = .readable
            lists[idx].privateNotes = read.entries.filter { !lists[idx].publicNotes.contains($0) }
            save(pubkey: keypair.pubkey)
        }
    }

    // MARK: - Ingest

    private func ingest(_ event: NostrEvent, keypair: Keypair, persist: Bool) async {
        // The parse below can await a remote-signer decrypt; another account
        // bootstrapping meanwhile swaps `loadedFor`. Re-check after the await
        // so a stale ingest never mutates the wrong account's lists.
        let bootstrappedFor = loadedFor
        if let dTag = ListChanges.dTag(of: event), ListChanges.isRemoval(event) {
            if event.pubkey == loadedFor, isNews(event, for: dTag) { remove(dTag, at: event.createdAt, pubkey: event.pubkey) }
            return
        }
        let read = await Nip51UserLists.parseNoteList(event, keypair: keypair)
        guard loadedFor == bootstrappedFor, event.pubkey == loadedFor else { return }
        if read == nil, !event.content.isEmpty, let dTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] {
            unansweredLists.insert(dTag)
        }
        guard let parsed = read else { return }
        guard isNews(event, for: parsed.dTag) else { return }
        show(parsed)
        if persist { save(pubkey: event.pubkey) }
    }

    // MARK: - Persistence

    private func loadFromDefaults(pubkey: String) {
        unreadVersions = UserDefaults.standard.dictionary(forKey: unreadKey(pubkey)) as? [String: Int] ?? [:]
        if let data = UserDefaults.standard.data(forKey: storageKey(pubkey)),
           let decoded = try? JSONDecoder().decode([NoteList].self, from: data) {
            lists = decoded
            listUpdatedAt = Dictionary(uniqueKeysWithValues: decoded.map { ($0.dTag, $0.createdAt) })
        } else {
            lists = []
            listUpdatedAt = [:]
        }
    }

    /// Not after a logout: a relay or a signer app may answer later than that.
    private func save(pubkey: String) {
        guard relayAccess.isLoggedIn(pubkey) else { return }
        if let data = try? JSONEncoder().encode(lists) {
            UserDefaults.standard.set(data, forKey: storageKey(pubkey))
        }
        if unreadVersions.isEmpty {
            UserDefaults.standard.removeObject(forKey: unreadKey(pubkey))
        } else {
            UserDefaults.standard.set(unreadVersions, forKey: unreadKey(pubkey))
        }
    }

    private func storageKey(_ pubkey: String) -> String { "note_lists_\(pubkey)" }
    private func unreadKey(_ pubkey: String) -> String { "note_lists_unread_\(pubkey)" }

    // MARK: - Sign

    /// Nil when encrypting or signing didn't work.
    private func sign(_ list: NoteList, keypair: Keypair) async -> NostrEvent? {
        let content: String
        if case .unreadable(let text) = list.privatePart {
            content = text
        } else if let text = try? await Nip51UserLists.buildNoteListPrivateContent(privateNotes: list.privateNotes, keypair: keypair) {
            content = text
        } else {
            return nil
        }
        return try? await Signer.sign(
            keypair: keypair,
            kind: Nip51UserLists.kindNoteList,
            tags: Nip51UserLists.buildNoteListTags(dTag: list.dTag, name: list.name, publicNotes: list.publicNotes),
            content: content,
            createdAt: list.createdAt
        )
    }

    // MARK: - Helpers

    private func topWriteRelays(pubkey: String) -> [String] {
        if let board = RelayScoreBoard.load(pubkey: pubkey) {
            let top = board.scoredRelays.prefix(5).map(\.url)
            if !top.isEmpty { return top }
        }
        return ["wss://relay.primal.net", "wss://nos.lol"]
    }

    private func uniqueDTag(forName name: String) -> String {
        let base = Nip51Lists.dTag(forName: name)
        let existing = Set(lists.map(\.dTag)).union(unreadVersions.keys).union(changes.tagsBeingChanged)
        if !existing.contains(base) { return base }
        var i = 2
        while existing.contains("\(base)-\(i)") { i += 1 }
        return "\(base)-\(i)"
    }
}
