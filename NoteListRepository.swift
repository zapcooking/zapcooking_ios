import Foundation
import Observation

/// Per-account note (bookmark) lists (NIP-51 kind 30003 "bookmark set").
/// See `PeopleListRepository` for the architectural pattern.
@Observable
@MainActor
final class NoteListRepository {
    static let shared = NoteListRepository()

    private(set) var lists: [NoteList] = []

    @ObservationIgnored private var loadedFor: String?
    @ObservationIgnored private var listUpdatedAt: [String: Int] = [:]

    /// Lists with a newer published version that the app hasn't read yet, and that version's date
    /// (by `d` tag). A signer app can take a minute to answer, or not answer at all. Until it does,
    /// these lists can't be changed. Saved, so a restart doesn't forget it.
    @ObservationIgnored private var unreadVersions: [String: Int] = [:]

    @ObservationIgnored private let relayAccess: ListRelays

    private static let indexerRelays = RelayDefaults.indexers

    init(relays: ListRelays? = nil) {
        relayAccess = relays ?? .live
    }

    // MARK: - Lifecycle

    func bootstrap(keypair: Keypair) async {
        let pubkey = keypair.pubkey
        if loadedFor != pubkey {
            loadFromDefaults(pubkey: pubkey)
            loadedFor = pubkey
        }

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

    @discardableResult
    func createList(name: String, initialNoteId: String? = nil, keypair: Keypair) -> NoteList? {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }

        let dTag = uniqueDTag(forName: trimmed)
        let now = NostrClock.now()
        var publicNotes: [String] = []
        if let id = initialNoteId?.lowercased(), Nip51UserLists.isHexId(id) {
            publicNotes.append(id)
        }
        let list = NoteList(
            pubkey: keypair.pubkey,
            dTag: dTag,
            name: trimmed,
            publicNotes: publicNotes,
            privateNotes: [],
            createdAt: now,
            privatePart: .readable
        )
        lists.append(list)
        listUpdatedAt[dTag] = now
        save(pubkey: keypair.pubkey)
        publish(list, keypair: keypair)
        return list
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

    func deleteList(dTag: String, keypair: Keypair) {
        guard let idx = lists.firstIndex(where: { $0.dTag == dTag }) else { return }
        lists.remove(at: idx)
        listUpdatedAt.removeValue(forKey: dTag)
        unreadVersions[dTag] = nil
        save(pubkey: keypair.pubkey)
        publishDeletion(dTag: dTag, keypair: keypair)
    }

    @discardableResult
    func addNote(_ id: String, to dTag: String, isPrivate: Bool, keypair: Keypair) async -> ListEditRefusal? {
        let normalized = id.lowercased()
        guard Nip51UserLists.isHexId(normalized) else { return nil }
        return await edit(dTag, keypair: keypair) { list in
            // Remove from both arrays first, then re-insert in target visibility.
            list.publicNotes.removeAll { $0 == normalized }
            list.privateNotes.removeAll { $0 == normalized }
            if isPrivate {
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
        guard var list = list(dTag: dTag), change(&list) else { return nil }
        if needsCheck(dTag) {
            let account = loadedFor
            await check(dTag, keypair: keypair)
            guard loadedFor == account, !needsCheck(dTag) else { return .notChecked }
        }
        guard let idx = lists.firstIndex(where: { $0.dTag == dTag }) else { return nil }
        list = lists[idx]
        guard change(&list) else { return nil }
        if case .unreadable = list.privatePart, list.privateNotes != lists[idx].privateNotes {
            return .privatePartUnreadable
        }
        list.createdAt = NostrClock.now()
        list.privatePart = list.privatePart ?? .readable
        lists[idx] = list
        listUpdatedAt[dTag] = list.createdAt
        save(pubkey: keypair.pubkey)
        publish(list, keypair: keypair)
        return nil
    }

    // MARK: - What the published list holds

    /// The app may hold less than the published list does, so a change could erase entries.
    private func needsCheck(_ dTag: String) -> Bool {
        unreadVersions[dTag] != nil || list(dTag: dTag)?.mayHaveLostPrivatePart == true
    }

    /// Reads the published list again. Afterwards `needsCheck` is still true if that didn't work out.
    private func check(_ dTag: String, keypair: Keypair) async {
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
        guard let have = listUpdatedAt[dTag] else { return true }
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
        guard let parsed = await Nip51UserLists.parseNoteList(event, keypair: keypair) else { return }
        guard loadedFor == bootstrappedFor, event.pubkey == loadedFor else { return }
        guard isNews(event, for: parsed.dTag) else { return }
        if let unread = unreadVersions[parsed.dTag], event.createdAt >= unread { unreadVersions[parsed.dTag] = nil }
        if let idx = lists.firstIndex(where: { $0.dTag == parsed.dTag }) {
            lists[idx] = parsed
        } else {
            lists.append(parsed)
        }
        listUpdatedAt[parsed.dTag] = event.createdAt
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

    private func save(pubkey: String) {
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

    // MARK: - Publish

    private func publish(_ list: NoteList, keypair: Keypair) {
        let tags = Nip51UserLists.buildNoteListTags(
            dTag: list.dTag,
            name: list.name,
            publicNotes: list.publicNotes
        )
        let createdAt = list.createdAt
        let relays = topWriteRelays(pubkey: keypair.pubkey)
        Task { @MainActor in
            let content: String
            do {
                if case .unreadable(let text) = list.privatePart {
                    content = text
                } else {
                    content = try await Nip51UserLists.buildNoteListPrivateContent(
                        privateNotes: list.privateNotes,
                        keypair: keypair
                    )
                }
            } catch { return }
            guard let event = try? await Signer.sign(
                keypair: keypair,
                kind: Nip51UserLists.kindNoteList,
                tags: tags,
                content: content,
                createdAt: createdAt
            ) else { return }
            await relayAccess.publish(event, relays)
        }
    }

    private func publishDeletion(dTag: String, keypair: Keypair) {
        let tags: [[String]] = [["d", dTag]]
        let createdAt = NostrClock.now()
        let relays = topWriteRelays(pubkey: keypair.pubkey)
        Task { @MainActor in
            guard let event = try? await Signer.sign(
                keypair: keypair,
                kind: Nip51UserLists.kindNoteList,
                tags: tags,
                content: "",
                createdAt: createdAt
            ) else { return }
            _ = await RelayPool.publish(event: event, to: relays, timeout: 6)
        }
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
        let existing = Set(lists.map(\.dTag)).union(unreadVersions.keys)
        if !existing.contains(base) { return base }
        var i = 2
        while existing.contains("\(base)-\(i)") { i += 1 }
        return "\(base)-\(i)"
    }
}
