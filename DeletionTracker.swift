import Foundation

/// Tracks NIP-09 (kind 5) deletion requests and says whether a post's author asked to delete it.
///
/// Without this, a deleted note stays visible: relays may keep their copy, and the local cache
/// certainly does. Requests come from the follows feed, open threads, profiles, search and the
/// check of a single quoted note.
///
/// Only the author of a post can delete it. A request says who signed it, but not who wrote the
/// posts it names, and it can arrive before them. So each id is kept with its signer, and
/// `isDeletedForEvent` compares that with the post's author when it is asked. A request counts
/// only when its signature is valid.
///
/// Every request it takes in is announced as `.eventDeletionRecorded`, whichever screen it came
/// in through, so that all open lists drop the posts.
///
/// Lookups never block: they only read memory under the lock. Files are read once at the start
/// and written on `saveQueue`.
nonisolated final class DeletionTracker: @unchecked Sendable {
    static let shared = DeletionTracker()

    /// Keeps a stream of requests from growing this without end. A full one is about 4 MB on disk.
    static let mostRequests = 50_000

    /// A burst of requests is written once.
    private static let saveDelay: DispatchTimeInterval = .milliseconds(750)
    /// And announced once: every open list goes through its posts each time.
    private static let announceDelay: DispatchTimeInterval = .milliseconds(100)

    private let defaults: UserDefaults
    private let file: URL?
    private let limit: Int

    private let lock = NSLock()
    /// Post id -> who signed a request naming it -> how many were kept before that one.
    private var signers: [String: [String: Int]] = [:]
    private var count = 0
    private var nextNumber = 0

    /// What older versions of the app saved: ids without a signer. It stays as it was.
    private var oldIds: Set<String> = []
    /// The requests saved by older versions have been checked and are in `signers`.
    private var savedAreChecked = false

    /// The file is there but can't be read right now. Nothing is written over it.
    private var isFileUnread = false
    private var isUnsaved = false
    private var isSaveQueued = false
    private var isSoonQueued = false
    /// Not announced yet. Author -> the posts they asked to delete.
    private var unannounced: [String: Set<String>] = [:]
    /// Goes up when everything is cleared, so that work begun before it adds nothing.
    private var round = 0

    /// Event ids already asked about over the network this session. A negative
    /// answer is cached too, or every re-render of a missing quote re-queries.
    private var checkedOverNetwork: Set<String> = []
    private var inflightChecks: [String: Task<Void, Never>] = [:]

    private let saveQueue = DispatchQueue(label: "talk.wisp.deletion-tracker.save", qos: .utility)

    /// Synchronous critical section for the async paths: `NSLock.lock()` is
    /// unavailable from an async context, a sync helper is not.
    private func withLock<T>(_ body: () -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body()
    }

    /// Everything but `shared` is for tests.
    init(defaults: UserDefaults = .standard, file: URL? = DeletionTracker.standardFile, limit: Int = DeletionTracker.mostRequests) {
        self.defaults = defaults
        self.file = file
        self.limit = limit
        oldIds = Set(defaults.stringArray(forKey: Self.oldKey) ?? [])
        readFile()
    }

    // MARK: - Asking

    /// Whether `author` asked to delete the post `eventId` that they wrote.
    ///
    /// An id saved by an older version has no signer. It counts for posts by an account on this
    /// phone, so that what a member deleted stays deleted. For everyone else's it counts only
    /// until the saved requests have been checked.
    func isDeletedForEvent(eventId: String, author: String) -> Bool {
        let (isSigned, isOld, isChecked) = withLock {
            (signers[eventId]?[author] != nil, oldIds.contains(eventId), savedAreChecked)
        }
        if isSigned { return true }
        guard isOld else { return false }
        return !isChecked || accounts().contains(author)
    }

    /// False when the author isn't known: then nobody can say whose request it is.
    func isDeleted(eventId: String, author: String?) -> Bool {
        guard let author else { return false }
        return isDeletedForEvent(eventId: eventId, author: author)
    }

    /// Whether `event` was deleted by its author, or is a repost of a post its author deleted. Who
    /// wrote that post comes only from the signed copy inside.
    func isDeleted(_ event: NostrEvent) -> Bool {
        if isDeletedForEvent(eventId: event.id, author: event.pubkey) { return true }
        guard let post = RepostedPost.copy(in: event) else { return false }
        return isDeletedForEvent(eventId: post.id, author: post.pubkey)
    }

    /// Old ids hide posts by everyone until `checkSavedRequests` is done.
    var isHidingOldIds: Bool { withLock { !savedAreChecked && !oldIds.isEmpty } }

    private func accounts() -> Set<String> { Set(defaults.stringArray(forKey: "wisp_accounts") ?? []) }

    // MARK: - Taking in requests

    /// Take in one request. True when it counts: it names a post and its signature is valid, or
    /// every post it names is already kept for its signer. Then the signature isn't checked again,
    /// so true says nothing about that copy's own signature.
    @discardableResult
    func ingest(_ request: NostrEvent) -> Bool { take(request, in: nil) }

    /// Take in several, away from the main thread. Returns those that count.
    @discardableResult
    func ingestBatch(_ events: [NostrEvent]) async -> [NostrEvent] {
        await take(events, in: withLock { round })
    }

    private func take(_ events: [NostrEvent], in round: Int) async -> [NostrEvent] {
        guard !events.isEmpty else { return [] }
        return await Task.detached(priority: .userInitiated) { [self] in
            events.filter { take($0, in: round) }
        }.value
    }

    private func take(_ request: NostrEvent, in round: Int?) -> Bool {
        let ids = Nip09.deletedEventIds(request)
        guard !ids.isEmpty else { return false }
        // Several relays send the same one, and it comes back at every start.
        if withLock({ ids.allSatisfy { signers[$0]?[request.pubkey] != nil } }) { return true }
        guard request.hasValidSignature() else { return false }
        keep(ids, by: request.pubkey, in: round)
        return true
    }

    /// For a private post, which is deleted on this phone only. No request is signed for it.
    func deleteOnThisPhone(_ eventId: String, by author: String) {
        keep([eventId], by: author, in: nil)
    }

    private func keep(_ ids: [String], by signer: String, in round: Int?) {
        let (isNew, isFull, isFirst) = withLock { () -> (Bool, Bool, Bool) in
            if let round, round != self.round { return (false, false, false) }
            let before = count
            let isFirst = unannounced.isEmpty
            for id in ids where signers[id]?[signer] == nil {
                signers[id, default: [:]][signer] = nextNumber
                unannounced[signer, default: []].insert(id)
                nextNumber += 1
                count += 1
            }
            if count > before { isUnsaved = true }
            return (count > before, count > limit, isFirst)
        }
        guard isNew else { return }
        if isFirst {
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.announceDelay) { [self] in announce() }
        }
        if isFull { makeRoom() }
        queueSave(soon: accounts().contains(signer))
    }

    private func announce() {
        let requests = withLock {
            defer { unannounced = [:] }
            return unannounced
        }
        guard !requests.isEmpty else { return }
        NotificationCenter.default.post(name: .eventDeletionRecorded, object: nil, userInfo: ["requests": requests])
    }

    /// Drops the oldest from strangers first, then those from people the member follows. What
    /// an account on this phone deleted is never dropped.
    private func makeRoom() {
        let own = accounts()
        let followed = own.reduce(into: Set<String>()) { all, account in
            all.formUnion(defaults.stringArray(forKey: "follow_pubkeys_\(account)") ?? [])
        }
        withLock {
            guard count > limit else { return }
            var found: [(isFollowed: Bool, number: Int, id: String, signer: String)] = []
            for (id, by) in signers {
                for (signer, number) in by where !own.contains(signer) {
                    found.append((followed.contains(signer), number, id, signer))
                }
            }
            found.sort { $0.isFollowed == $1.isFollowed ? $0.number < $1.number : !$0.isFollowed }
            // Some more than needed, or the next one would have to do this again.
            for entry in found.prefix(count - limit * 9 / 10) {
                signers[entry.id]?[entry.signer] = nil
                if signers[entry.id]?.isEmpty == true { signers[entry.id] = nil }
                count -= 1
            }
        }
    }

    // MARK: - The requests saved by older versions

    /// Takes in the saved requests. Until this has been done once, old ids hide posts by
    /// everyone. If the app is closed before the end, the next start begins again.
    /// `load` returns nil when they can't be read.
    func checkSavedRequests(_ load: () async -> [NostrEvent]?) async {
        let round = withLock { self.round }
        guard let requests = await load() else { return }
        _ = await take(requests.sorted { $0.createdAt < $1.createdAt }, in: round)
        let isFirst = withLock { () -> Bool in
            guard round == self.round, !savedAreChecked else { return false }
            savedAreChecked = true
            isUnsaved = true
            return true
        }
        // In one file with the requests, so one is never saved without the other.
        if isFirst { await save() }
    }

    // MARK: - On-demand check

    /// Ask relays once whether `author` retracted `eventId`, and return the
    /// answer. Repeat calls for the same id reuse the first result — including
    /// a negative one — for the rest of the session.
    ///
    /// Callers should already be showing a placeholder: this explains a note
    /// that failed to render, and is never a gate on one that succeeded.
    @discardableResult
    func check(eventId: String, author: String?, relayHints: [String]) async -> Bool {
        guard let author else { return false }
        if isDeleted(eventId: eventId, author: author) { return true }

        let (existing, alreadyChecked) = withLock {
            (inflightChecks[eventId], checkedOverNetwork.contains(eventId))
        }

        if let existing {
            await existing.value
            return isDeleted(eventId: eventId, author: author)
        }
        if alreadyChecked { return false }

        let relays = checkRelays(hints: relayHints)
        let task = Task {
            let filter = await Nip09.deletionFilter(eventId: eventId, authors: [author])
            let events = await RelayPool.query(relays: relays, filter: filter, timeout: 5)
            await ingestBatch(events)
        }
        withLock { inflightChecks[eventId] = task }

        await task.value

        withLock {
            inflightChecks[eventId] = nil
            checkedOverNetwork.insert(eventId)
        }

        return isDeleted(eventId: eventId, author: author)
    }

    /// The quote's own relay hints first — a deletion request travels to the
    /// relays that carried the note — then the generic fallback set.
    private func checkRelays(hints: [String]) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for url in hints + RelayDefaults.fallbacks {
            guard let canon = RelayUrlValidator.canonicalize(url) else { continue }
            if seen.insert(canon).inserted { out.append(canon) }
        }
        return Array(out.prefix(6))
    }

    /// Stops the network checks. What was deleted stays known: the accounts that stay on this
    /// phone need it.
    func stopChecks() {
        let tasks = withLock { () -> [Task<Void, Never>] in
            defer {
                checkedOverNetwork.removeAll()
                inflightChecks.removeAll()
            }
            return Array(inflightChecks.values)
        }
        tasks.forEach { $0.cancel() }
    }

    /// Drop everything, in memory and on disk, when all of the app's data is deleted.
    func clear() {
        stopChecks()
        withLock {
            round += 1
            signers.removeAll()
            count = 0
            oldIds.removeAll()
            savedAreChecked = false
            isFileUnread = false
            isUnsaved = false
        }
        defaults.removeObject(forKey: Self.oldKey)
        // After a write that is under way.
        saveQueue.sync { if let file { try? FileManager.default.removeItem(at: file) } }
    }

    // MARK: - Persistence

    private static let oldKey = "nip09_deleted_event_ids"

    static var standardFile: URL? {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first?
            .appendingPathComponent("wisp", isDirectory: true)
            .appendingPathComponent("deletion_requests.json")
    }

    /// `ids[n]` was named in a request signed by `signers[by[n]]`. The oldest is first.
    nonisolated private struct Saved: Codable {
        var isChecked: Bool
        var signers: [String]
        var ids: [String]
        var by: [Int]
    }

    private func readFile() {
        guard let file, FileManager.default.fileExists(atPath: file.path) else {
            return withLock { isFileUnread = false }
        }
        guard let data = try? Data(contentsOf: file) else {
            return withLock { isFileUnread = true }
        }
        // A damaged file is as good as none: the saved requests are checked again.
        let saved = try? JSONDecoder().decode(Saved.self, from: data)
        withLock {
            isFileUnread = false
            guard let saved else { return }
            for (id, index) in zip(saved.ids, saved.by) where saved.signers.indices.contains(index) {
                guard signers[id]?[saved.signers[index]] == nil else { continue }
                signers[id, default: [:]][saved.signers[index]] = nextNumber
                nextNumber += 1
                count += 1
            }
            if saved.isChecked { savedAreChecked = true }
        }
    }

    /// `soon`: what an account on this phone deleted, so that closing the app doesn't lose it.
    private func queueSave(soon: Bool) {
        let isQueued = withLock { () -> Bool in
            if soon {
                defer { isSoonQueued = true }
                return isSoonQueued
            }
            defer { isSaveQueued = true }
            return isSaveQueued
        }
        guard !isQueued else { return }
        saveQueue.asyncAfter(deadline: .now() + (soon ? .seconds(0) : Self.saveDelay)) { [self] in
            withLock { if soon { isSoonQueued = false } else { isSaveQueued = false } }
            write()
        }
    }

    /// Writes now what isn't saved yet.
    func save() async {
        await withCheckedContinuation { done in
            saveQueue.async { [self] in
                write()
                done.resume()
            }
        }
    }

    /// Only on `saveQueue`.
    private func write() {
        guard let file, withLock({ isUnsaved }) else { return }
        if withLock({ isFileUnread }) { readFile() }
        let entries = withLock { () -> (isChecked: Bool, requests: [(number: Int, id: String, signer: String)])? in
            guard !isFileUnread else { return nil }
            isUnsaved = false
            return (savedAreChecked, signers.flatMap { id, by in by.map { ($0.value, id, $0.key) } })
        }
        guard let entries else { return }

        var saved = Saved(isChecked: entries.isChecked, signers: [], ids: [], by: [])
        var indexes: [String: Int] = [:]
        for entry in entries.requests.sorted(by: { $0.number < $1.number }) {
            let index = indexes[entry.signer] ?? saved.signers.count
            if index == saved.signers.count {
                indexes[entry.signer] = index
                saved.signers.append(entry.signer)
            }
            saved.ids.append(entry.id)
            saved.by.append(index)
        }
        do {
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try JSONEncoder().encode(saved).write(to: file, options: .atomic)
        } catch {
            withLock { isUnsaved = true }
        }
    }
}
