import Foundation

/// Draft changes no relay has yet, kept on the phone per account until one
/// says OK: edits still being typed, saves, and deletes.
///
/// Held as text, like the composer's own autosave. Private replies never get
/// here: the composer doesn't save them.
@MainActor
enum WaitingDrafts {
    struct Entry: Codable, Equatable {
        let dTag: String
        let kind: Int
        var content = ""
        var tags: [[String]] = []
        var draftType: String?
        var createdAt: Int
        var isDelete = false
        /// The relays' version this was made from, 0 for none. A newer one there
        /// comes from another device.
        var base = 0
        /// The signed event, once there is one, so sending it again never asks
        /// a signer app twice.
        var signed: String?
        /// Every version this phone sent without hearing back. One of them on a
        /// relay isn't from another device.
        var sent: [String] = []

        var draft: Nip37.Draft {
            Nip37.Draft(dTag: dTag, innerKind: kind, content: content, tags: tags, createdAt: createdAt,
                        wrapperEventId: "", draftType: draftType, isWaiting: true, base: base)
        }
    }

    /// Edits are what an open composer holds. They only count as a save once
    /// it closes, and Discard drops them without touching the last save.
    enum Shelf: String, CaseIterable { case edits = "draft_edits", saves = "drafts_waiting" }

    /// The versions that reached a relay since the app started, for a composer
    /// that was opened before they did.
    private static var arrived: [String: Int] = [:]

    nonisolated static func key(_ shelf: Shelf, _ pubkey: String) -> String { "\(shelf.rawValue)_\(pubkey)" }

    static func entries(_ shelf: Shelf, _ pubkey: String) -> [String: Entry] {
        guard let data = UserDefaults.standard.data(forKey: key(shelf, pubkey)) else { return [:] }
        return (try? JSONDecoder().decode([String: Entry].self, from: data)) ?? [:]
    }

    /// The newest change to each draft.
    static func newest(_ pubkey: String) -> [String: Entry] {
        entries(.saves, pubkey).merging(entries(.edits, pubkey)) { $0.createdAt > $1.createdAt ? $0 : $1 }
    }

    /// Keep a change, dated after the ones it replaces. Returns it as kept.
    @discardableResult
    static func keep(_ entry: Entry, on shelf: Shelf, _ pubkey: String) -> Entry {
        var entry = entry
        let edits = entries(.edits, pubkey)[entry.dTag], saved = entries(.saves, pubkey)[entry.dTag]
        // Of two versions sent with the same date, relays may keep the older.
        let earliest = max(edits?.createdAt ?? 0, saved.map { $0.createdAt + (shelf == .saves ? 1 : 0) } ?? 0)
        entry.createdAt = max(entry.createdAt, earliest)
        for known in [edits, saved].compactMap({ $0 }) {
            entry.base = min(entry.base, known.base)
            entry.sent += known.sent.filter { !entry.sent.contains($0) }
        }
        put(entry, on: shelf, pubkey)
        return entry
    }

    /// Replace a change as it is.
    static func put(_ entry: Entry, on shelf: Shelf, _ pubkey: String) {
        var all = entries(shelf, pubkey)
        all[entry.dTag] = entry
        store(all, shelf, pubkey)
    }

    /// Forget a draft's changes up to a version, from both shelves or one.
    static func remove(_ dTag: String, upTo createdAt: Int = .max, from shelves: [Shelf] = Shelf.allCases, _ pubkey: String) {
        for shelf in shelves {
            var all = entries(shelf, pubkey)
            guard let known = all[dTag], known.createdAt <= createdAt else { continue }
            all[dTag] = nil
            store(all, shelf, pubkey)
        }
    }

    /// A relay has this version. Edits typed since were made from it.
    static func confirm(_ dTag: String, at createdAt: Int, _ pubkey: String) {
        arrived[pubkey + dTag] = max(createdAt, arrived[pubkey + dTag] ?? 0)
        remove(dTag, upTo: createdAt, from: [.saves], pubkey)
        for shelf in Shelf.allCases {
            guard var left = entries(shelf, pubkey)[dTag], left.base < createdAt else { continue }
            left.base = createdAt
            put(left, on: shelf, pubkey)
        }
    }

    static func hasArrived(_ dTag: String, at createdAt: Int, _ pubkey: String) -> Bool {
        arrived[pubkey + dTag] ?? 0 >= createdAt
    }

    /// The relays' version that text last saved at `savedAt` was made from:
    /// `base`, or a save of our own that got there since.
    static func base(_ dTag: String, savedAt: Int, base: Int, _ pubkey: String) -> Int {
        guard let own = arrived[pubkey + dTag], own <= savedAt else { return base }
        return max(own, base)
    }

    // MARK: - Another device's changes

    /// Compare what waits with the newest version on the relays, if any, and
    /// the last request to delete it. Changed on another device too, both
    /// versions are kept: the relays' as it is, this phone's as a new draft.
    /// Returns the `d` tag this phone's is under.
    @discardableResult
    static func settle(_ dTag: String, with remote: NostrEvent?, retractedAt: Int = 0, _ pubkey: String) -> String {
        if let remote, let saved = entries(.saves, pubkey)[dTag] {
            if saved.signed.flatMap(NostrEvent.fromJSON)?.id == remote.id {
                confirm(dTag, at: remote.createdAt, pubkey)
                if !saved.isDelete { DraftCopies.keep([remote], pubkey) }
            } else if saved.isDelete, remote.createdAt >= saved.createdAt {
                // Saved again elsewhere after it was deleted here.
                remove(dTag, from: [.saves], pubkey)
            }
        }
        guard let entry = newest(pubkey)[dTag], !entry.isDelete else { return dTag }
        if let remote, remote.createdAt > max(entry.base, retractedAt), !entry.sent.contains(remote.id),
           !Nip37.isDeleted(remote), !Nip37.isExpired(remote) {
            return fork(dTag, pubkey)
        }
        // Newer than what it replaces, or relays would refuse it.
        let latest = max(remote?.createdAt ?? 0, retractedAt)
        for shelf in Shelf.allCases {
            guard var left = entries(shelf, pubkey)[dTag], !left.isDelete, left.createdAt <= latest else { continue }
            left.createdAt = latest + 1
            left.signed = nil
            put(left, on: shelf, pubkey)
        }
        return dTag
    }

    private static func fork(_ dTag: String, _ pubkey: String) -> String {
        let new = Nip37.newDraftId()
        for shelf in Shelf.allCases {
            guard let old = entries(shelf, pubkey)[dTag], !old.isDelete else { continue }
            remove(dTag, from: [shelf], pubkey)
            put(Entry(dTag: new, kind: old.kind, content: old.content, tags: old.tags,
                      draftType: old.draftType, createdAt: old.createdAt), on: shelf, pubkey)
            ComposeViewModel.moveAutosave(from: dTag, savedAt: old.createdAt, to: new, pubkey: pubkey)
        }
        return new
    }

    private static func store(_ all: [String: Entry], _ shelf: Shelf, _ pubkey: String) {
        guard !all.isEmpty, let data = try? JSONEncoder().encode(all) else {
            UserDefaults.standard.removeObject(forKey: key(shelf, pubkey))
            return
        }
        UserDefaults.standard.set(data, forKey: key(shelf, pubkey))
    }
}

extension DraftRelays {
    /// Keep the draft on the phone, then send it. Until a relay has it, it
    /// `isWaiting` and is sent again later. Returns it as saved: under another
    /// `d` tag if the draft was changed on another device meanwhile.
    @discardableResult
    func save(_ draft: Nip37.Draft, keypair: Keypair) async -> Nip37.Draft {
        let me = keypair.pubkey
        let kept = WaitingDrafts.keep(
            .init(dTag: draft.dTag, kind: draft.innerKind, content: draft.content, tags: draft.tags,
                  draftType: draft.draftType, createdAt: draft.createdAt, base: draft.base ?? 0),
            on: .saves, me
        )
        WaitingDrafts.remove(draft.dTag, upTo: kept.createdAt, from: [.edits], me)
        let dTag = await settleSaves([draft.dTag], keypair: keypair)[draft.dTag] ?? draft.dTag
        guard let entry = WaitingDrafts.entries(.saves, me)[dTag], !entry.isDelete else {
            // Sent from somewhere else while this one was asking.
            var saved = kept.draft
            saved.isWaiting = !WaitingDrafts.hasArrived(kept.dTag, at: kept.createdAt, me)
            return saved
        }
        var saved = entry.draft
        saved.isWaiting = !(await send(entry, keypair: keypair))
        return saved
    }

    /// Send everything that waits. `askSigner` is for when the person is
    /// looking at their drafts: a signer app may show a prompt. `settled` when
    /// what waits has just been compared with the relays.
    func sendWaiting(for keypair: Keypair, askSigner: Bool, settled: Bool = false) async {
        guard Signer.canSign(keypair) else { return }
        func toSend() -> [WaitingDrafts.Entry] {
            WaitingDrafts.entries(.saves, keypair.pubkey).values
                .filter { $0.signed != nil || askSigner || !keypair.isRemote }
                .sorted { $0.createdAt < $1.createdAt }
        }
        if !settled { await settleSaves(toSend().filter { !$0.isDelete }.map(\.dTag), keypair: keypair) }
        for entry in toSend() { await send(entry, keypair: keypair) }
    }

    /// Compare these with the relays before they are sent, or they would
    /// replace what another device saved. Returns their `d` tags after that.
    @discardableResult
    private func settleSaves(_ dTags: [String], keypair: Keypair) async -> [String: String] {
        guard !dTags.isEmpty else { return [:] }
        var filter = NostrFilter()
        filter.kinds = [Nip37.kindDraft]
        filter.authors = [keypair.pubkey]
        filter.dTags = dTags
        let asked = filter
        async let found = query(await homes(keypair), asked)
        async let retracted = retractions(of: dTags, keypair: keypair)
        let newest = Self.newest(await found, author: keypair.pubkey), gone = await retracted
        return Dictionary(uniqueKeysWithValues: dTags.map {
            ($0, WaitingDrafts.settle($0, with: newest[$0], retractedAt: gone[$0] ?? 0, keypair.pubkey))
        })
    }

    @discardableResult
    func send(_ entry: WaitingDrafts.Entry, keypair: Keypair) async -> Bool {
        // Relays refuse one that expired while it waited.
        func signed(_ entry: WaitingDrafts.Entry) -> NostrEvent? {
            entry.signed.flatMap(NostrEvent.fromJSON).flatMap { Nip37.isExpired($0) ? nil : $0 }
        }
        var event = signed(entry)
        if event == nil {
            event = await sign(entry, keypair: keypair)
            // Changed, deleted or logged out of meanwhile: this one is no longer wanted.
            guard let new = event,
                  var kept = WaitingDrafts.entries(.saves, keypair.pubkey)[entry.dTag],
                  kept.createdAt == entry.createdAt, kept.isDelete == entry.isDelete else { return false }
            if let already = signed(kept) {
                // Sent from two places at once: one event, not two versions.
                event = already
            } else {
                kept.signed = new.toJSON()
                kept.sent.append(new.id)
                WaitingDrafts.put(kept, on: .saves, keypair.pubkey)
            }
        }
        // A delete goes everywhere the draft may be.
        let relays = entry.isDelete ? await homes(keypair) : await saveRelays(keypair)
        guard let event, !(await publish(event, relays)).isEmpty else { return false }
        WaitingDrafts.confirm(entry.dTag, at: entry.createdAt, keypair.pubkey)
        if !entry.isDelete { DraftCopies.keep([event], keypair.pubkey) }
        return true
    }

    private func sign(_ entry: WaitingDrafts.Entry, keypair: Keypair) async -> NostrEvent? {
        var content = ""
        if !entry.isDelete {
            let json = Nip37.serializeInner(
                pubkeyHex: keypair.pubkey, innerKind: entry.kind, content: entry.content,
                tags: entry.tags, createdAt: entry.createdAt
            )
            guard let cipher = try? await Signer.nip44Encrypt(
                keypair: keypair, peerPubkey: keypair.pubkey, plaintext: json
            ) else { return nil }
            content = cipher
        }
        return try? await Signer.sign(
            keypair: keypair, kind: Nip37.kindDraft,
            tags: Nip37.wrapperTags(dTag: entry.dTag, innerKind: entry.kind, draftType: entry.draftType, createdAt: entry.createdAt),
            content: content, createdAt: entry.createdAt
        )
    }
}
