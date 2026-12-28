import Foundation
import ObjectBox
import os

/// Actor wrapper around the `DmMessageEntity` ObjectBox box. Mirrors `GroupStore`'s
/// debounced batched-write pattern so we don't pay a `box.put` per incoming DM, and
/// gives `DmRepository` durable storage so conversations survive cold start (Android
/// `DmPersistence`). Decrypted messages are stored as a JSON payload column keyed by
/// `"<owner>|<giftWrapId>"` for idempotent upsert.
actor DmStore {

    static let shared = DmStore()

    private var box: Box<DmMessageEntity>?

    private var pending: [DmMessageEntity] = []
    private var flushTask: Task<Void, Never>?

    /// Debounce window. Matches `GroupStore` / the Android client.
    private let flushThreshold = 50

    private func ensureBox() -> Box<DmMessageEntity>? {
        if box == nil { box = ObjectBoxSetup.store.box(for: DmMessageEntity.self) }
        return box
    }

    // MARK: - In the order they were made

    private enum Write {
        case row(ownerPubkey: String, conversationKey: String, msg: DmMessage)
        case own(DmMessage, replacing: String, ownerPubkey: String, conversationKey: String, round: Int, keepsReactions: Bool)
    }

    /// What isn't taken in yet. A write joins it before its caller goes on, so an older state of
    /// a message can't come after a newer one, whichever call reaches the actor first.
    private nonisolated let line = OSAllocatedUnfairLock(initialState: [Write]())

    private func takeIn() {
        let writes = line.withLock { line in
            defer { line = [] }
            return line
        }
        for write in writes {
            switch write {
            case let .row(owner, key, msg): add(ownerPubkey: owner, conversationKey: key, msg: msg)
            case let .own(msg, old, owner, key, round, keeps):
                put(msg, replacing: old, ownerPubkey: owner, conversationKey: key, round: round, keepsReactions: keeps)
            }
        }
    }

    // MARK: - Our own messages on their way

    /// Raised whenever an account's messages are deleted. A message that was still being sent then
    /// isn't saved any more.
    private nonisolated static let rounds = OSAllocatedUnfairLock(initialState: [String: Int]())
    private nonisolated static let everyone = ""

    nonisolated static func round(of ownerPubkey: String) -> Int {
        rounds.withLock { ($0[everyone] ?? 0) + ($0[ownerPubkey] ?? 0) }
    }

    private nonisolated static func endRound(of ownerPubkey: String) {
        rounds.withLock { $0[ownerPubkey, default: 0] += 1 }
    }

    /// Saves it right away, in place of the row with `replacing` as its `giftWrapId`.
    /// `keepsReactions`: the saved ones stay, for a message that isn't in memory.
    nonisolated(nonsending) func save(_ msg: DmMessage, replacing old: String, ownerPubkey: String, conversationKey: String,
                                      round: Int, keepsReactions: Bool) async {
        line.withLock {
            $0.append(.own(msg, replacing: old, ownerPubkey: ownerPubkey, conversationKey: conversationKey, round: round, keepsReactions: keepsReactions))
        }
        await takeIn()
    }

    private func put(_ msg: DmMessage, replacing old: String, ownerPubkey: String, conversationKey: String,
                     round: Int, keepsReactions: Bool) {
        guard !ownerPubkey.isEmpty, !msg.giftWrapId.isEmpty, round == Self.round(of: ownerPubkey) else { return }
        flushNow()
        guard let box = ensureBox() else { return }
        do {
            let key = "\(ownerPubkey)|\(old)"
            let existing = try box.query { DmMessageEntity.ownerPlusGiftWrap == key }.build().findFirst()
            var msg = msg
            if keepsReactions, let saved = existing?.toEntry()?.msg { msg.reactions = saved.reactions }
            let entity = DmMessageEntity(ownerPubkey: ownerPubkey, conversationKey: conversationKey, msg: msg)
            entity.id = existing?.id ?? 0
            try box.put(entity)
        } catch {}
    }

    // MARK: - Write (debounced upsert)

    nonisolated func enqueue(ownerPubkey: String, conversationKey: String, msg: DmMessage) {
        line.withLock { $0.append(.row(ownerPubkey: ownerPubkey, conversationKey: conversationKey, msg: msg)) }
        Task { await takeIn() }
    }

    private func add(ownerPubkey: String, conversationKey: String, msg: DmMessage) {
        guard !ownerPubkey.isEmpty, !msg.giftWrapId.isEmpty else { return }
        let entity = DmMessageEntity(ownerPubkey: ownerPubkey, conversationKey: conversationKey, msg: msg)
        pending.append(entity)
        if pending.count >= flushThreshold {
            flushNow()
        } else {
            scheduleFlush()
        }
    }

    private func scheduleFlush() {
        if flushTask != nil { return }
        flushTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            await self?.flushNow()
        }
    }

    private func flushNow() {
        flushTask?.cancel()
        flushTask = nil
        guard !pending.isEmpty, let box = ensureBox() else { return }

        // Collapse to the latest state per key so a message + its later reaction edits
        // (each enqueued as a fresh entity) write once with the newest payload, and a
        // unique-key in-batch collision can't abort the whole put.
        var latest: [String: DmMessageEntity] = [:]
        for e in pending { latest[e.ownerPlusGiftWrap] = e }
        pending.removeAll()
        let entities = Array(latest.values)

        do {
            // Resolve existing row ids so put() updates in place (upsert) rather than
            // tripping the unique constraint on ownerPlusGiftWrap.
            for e in entities {
                if let existing = try box.query({ DmMessageEntity.ownerPlusGiftWrap == e.ownerPlusGiftWrap })
                    .build().findFirst() {
                    e.id = existing.id
                }
            }
            try box.put(entities)
        } catch {}
    }

    // MARK: - Read

    /// All persisted messages for the account, as `(conversationKey, DmMessage)` pairs.
    /// Unordered — `DmRepository` sorts each conversation by `createdAt` on hydration.
    func loadAll(ownerPubkey: String) -> [(convKey: String, msg: DmMessage)] {
        guard !ownerPubkey.isEmpty, let box = ensureBox() else { return [] }
        do {
            let query = try box.query { DmMessageEntity.ownerPubkey == ownerPubkey }.build()
            let entities = try query.find()
            return entities.compactMap { $0.toEntry() }
        } catch { return [] }
    }

    /// True when the store can't be read.
    func hasMessages(ownerPubkey: String) -> Bool {
        takeIn()
        if pending.contains(where: { $0.ownerPubkey == ownerPubkey }) { return true }
        guard let box = ensureBox() else { return true }
        do {
            return try box.query { DmMessageEntity.ownerPubkey == ownerPubkey }.build().count() > 0
        } catch { return true }
    }

    // MARK: - Maintenance

    func deleteAllForOwner(_ ownerPubkey: String) {
        // Messages still waiting to be saved, or on their way, would come back a moment later.
        Self.endRound(of: ownerPubkey)
        takeIn()
        pending.removeAll { $0.ownerPubkey == ownerPubkey }
        guard !ownerPubkey.isEmpty, let box = ensureBox() else { return }
        do {
            let query = try box.query { DmMessageEntity.ownerPubkey == ownerPubkey }.build()
            _ = try query.remove()
        } catch {}
    }

    /// Drop every persisted DM across all owners. Called from `AppDataWipe` on logout.
    func removeAll() {
        Self.endRound(of: Self.everyone)
        takeIn()
        flushTask?.cancel()
        flushTask = nil
        pending.removeAll()
        guard let box = ensureBox() else { return }
        try? box.removeAll()
    }
}
