import Foundation
import Observation

/// Top-level NIP-29 controller. Mirrors the Kotlin `GroupListViewModel`.
/// Owns the per-group subscription lifecycle, executes user actions
/// (create / join / leave / admin), publishes the kind-10009 list to
/// keep other devices in sync, and feeds incoming events into the repository.
@Observable
@MainActor
final class GroupListViewModel {

    let keypair: Keypair
    let repository: GroupRepository

    @ObservationIgnored private let pool: GroupRelayPool
    /// Sends the kind-10009 list. Tests replace it, so they stay offline.
    @ObservationIgnored private let sendList: (NostrEvent, [String]) async -> Void
    @ObservationIgnored private var groupTasks: [String: [Task<Void, Never>]] = [:]
    @ObservationIgnored private var subIds: [String: [String]] = [:]
    @ObservationIgnored private var started = false
    /// After an account switch, what is still running must not connect again.
    @ObservationIgnored private var isStopped = false
    /// The relays of joins that wait for an answer. They need the connection before the room is added.
    @ObservationIgnored private var relaysOfJoins: [String] = []

    /// Surface for UI toasts on join/admin failures.
    var lastJoinError: JoinError?
    var lastAdminError: AdminError?
    var isJoining = false

    /// Set by `MainView` when the user taps a `wss://host'<groupid>` link in
    /// note content. `MessagesView` observes this, switches to the rooms
    /// sub-tab, joins (idempotent), pushes the room onto its NavigationPath,
    /// and clears the value back to nil.
    var pendingChatDeepLink: ChatDeepLink?

    /// Default + indexer relays where we'll look for the user's own kind-10009 list
    /// at startup so other-device joins surface here too.
    private static let listLookupRelays: [String] = [
        Nip29.defaultGroupRelay,
        "wss://relay.primal.net",
        "wss://nos.lol",
        "wss://relay.nostr.band"
    ]

    /// How long a relay gets to answer a change. Tests shorten it.
    @ObservationIgnored private let answerTimeout: TimeInterval

    /// New rooms the relay was asked for without answering, so it may have made them.
    @ObservationIgnored private var unansweredRooms: Set<String> = []

    init(keypair: Keypair, pool: GroupRelayPool = .shared, answerTimeout: TimeInterval = 10,
         sendList: @escaping (NostrEvent, [String]) async -> Void = { _ = await RelayPool.publish(event: $0, to: $1) }) {
        self.keypair = keypair
        self.pool = pool
        self.answerTimeout = answerTimeout
        self.sendList = sendList
        self.repository = GroupRepository(ownerPubkey: keypair.pubkey)
    }

    // MARK: - Lifecycle

    func start() async {
        guard !started else { return }
        started = true
        isStopped = false
        await repository.seedFromDisk()
        // Subscribe to every cached group.
        for room in repository.joinedGroups {
            await ensureRelayAndSubscribe(relayUrl: room.relayUrl, groupId: room.groupId)
        }
        // Sync from kind-10009 (other-device joins).
        await syncFromRemoteGroupList()
    }

    func stop() {
        for tasks in groupTasks.values { for t in tasks { t.cancel() } }
        groupTasks.removeAll()
        subIds.removeAll()
        Task { [pool, pubkey = keypair.pubkey] in await pool.shutdownAll(ownedBy: pubkey) }
        started = false
        isStopped = true
    }

    // MARK: - Per-group subscriptions

    private func ensureRelayAndSubscribe(relayUrl: String, groupId: String) async {
        guard !isStopped else { return }
        await pool.ensureRelay(relayUrl, keypair: keypair)
        subscribeToGroup(relayUrl: relayUrl, groupId: groupId)
    }

    private static func subId(_ suffix: String, groupId: String) -> String { "grp-\(suffix)-\(groupId.prefix(12))" }

    private func subscribeToGroup(relayUrl: String, groupId: String) {
        let key = "\(relayUrl)|\(groupId)"
        if subIds[key] != nil { return }   // Already subscribed.

        var ids: [String] = []
        var tasks: [Task<Void, Never>] = []

        func add(filter: NostrFilter, suffix: String) {
            let subId = Self.subId(suffix, groupId: groupId)
            ids.append(subId)
            let task = Task { [weak self] in
                guard let self else { return }
                let stream = await self.pool.subscribe(relayUrl: relayUrl, filter: filter, subId: subId, ownedBy: self.keypair.pubkey)
                for await item in stream {
                    switch item {
                    case .event(let event):
                        await self.handleIncoming(event: event, relayUrl: relayUrl, groupId: groupId)
                    case .authUnavailable, .authFailed, .notMember, .closed:
                        // Relay refused this sub (watch-only, rejected AUTH, or
                        // not a member); the stream is finished. Surfacing to
                        // the group UI is the feature layer's hook — same
                        // classification family as `RecipeSaveGate.needsKey`.
                        return
                    }
                }
            }
            tasks.append(task)
        }

        add(filter: NostrFilter(kinds: [Nip29.kindChatMessage], hTags: [groupId], limit: 100), suffix: "msg")
        add(filter: NostrFilter(kinds: [Nip29.kindGroupMetadata], dTags: [groupId]), suffix: "meta")
        add(filter: NostrFilter(kinds: [Nip29.kindGroupAdmins],   dTags: [groupId]), suffix: "admins")
        add(filter: NostrFilter(kinds: [Nip29.kindGroupMembers],  dTags: [groupId]), suffix: "members")
        add(filter: NostrFilter(kinds: [7], hTags: [groupId], limit: 500), suffix: "react")

        subIds[key] = ids
        groupTasks[key] = tasks
    }

    /// For a room that is no longer on the list.
    private func unsubscribeFromGroup(relayUrl: String, groupId: String) async {
        await endSubscriptions(relayUrl: relayUrl, groupId: groupId)
        await releaseRelayIfUnused(relayUrl)
    }

    private func endSubscriptions(relayUrl: String, groupId: String) async {
        let key = "\(relayUrl)|\(groupId)"
        if let ids = subIds.removeValue(forKey: key) {
            for sid in ids { await pool.cancelSubscription(relayUrl: relayUrl, subId: sid, ownedBy: keypair.pubkey) }
        }
        if let tasks = groupTasks.removeValue(forKey: key) { for t in tasks { t.cancel() } }
    }

    private func handleIncoming(event: NostrEvent, relayUrl: String, groupId: String) async {
        switch event.kind {
        case Nip29.kindChatMessage:
            // Guideline 1.2: a blocked or reported author's messages, and a
            // reported message, never enter the room — so they can't flip its
            // unread flag or become its Chat Rooms preview. Messages already
            // stored when the block lands are filtered at read time
            // (`GroupRoom.visibleMessages`).
            if MuteRepository.shared.isBlocked(event.pubkey.lowercased())
                || ReportedContent.shared.isHidden(pubkey: event.pubkey)
                || ReportedContent.shared.isHidden(eventId: event.id) {
                return
            }
            let replyId = Nip29.extractReplyId(from: event)
            let emojiTags = ContentParser.parseEmojiTags(event.tags)
            // Clamp so a sender with a fast clock can't pin their message below
            // every subsequent (correctly-stamped) reply.
            let msg = GroupMessage(id: event.id, senderPubkey: event.pubkey,
                                   content: event.content,
                                   createdAt: NostrClock.clampIncoming(event.createdAt),
                                   replyToId: replyId, emojiTags: emojiTags)
            repository.addMessage(msg, relayUrl: relayUrl, groupId: groupId)
            // Eagerly load any custom-emoji images referenced by this message.
            for url in emojiTags.values { EmojiImageCache.shared.ensureLoaded(url) }
            // Kick off profile fetch for the sender if we don't have it cached yet.
            Task { await self.requestProfileIfNeeded(event.pubkey) }

        case Nip29.kindGroupMetadata:
            if let metadata = Nip29.parseGroupMetadata(event) {
                repository.updateMetadata(metadata, relayUrl: relayUrl)
            }

        case Nip29.kindGroupAdmins:
            let admins = Nip29.parseGroupAdminPubkeys(event)
            repository.updateAdmins(admins, relayUrl: relayUrl, groupId: groupId)

        case Nip29.kindGroupMembers:
            let members = Nip29.parseGroupMembers(event)
            repository.updateMembers(members, relayUrl: relayUrl, groupId: groupId)

        case 7:
            // Reaction. e-tag = message id, h-tag = group id.
            guard let messageId = event.tags.first(where: { $0.count >= 2 && $0[0] == "e" })?[1] else { return }
            let emoji = event.content.isEmpty ? "+" : event.content
            let emojiUrl = event.tags.first(where: { $0.count >= 3 && $0[0] == "emoji" && $0[1] == emoji })?[2]
            repository.addReaction(messageId: messageId, reactorPubkey: event.pubkey,
                                   emoji: emoji, emojiUrl: emojiUrl,
                                   relayUrl: relayUrl, groupId: groupId)

        default:
            break
        }
    }

    // MARK: - Create

    /// `groupId` comes from `NewRoomIds`, so trying again asks for the same room.
    func createGroup(relayUrl: String, groupId: String, name: String,
                     isPrivate: Bool = false, isClosed: Bool = false,
                     isRestricted: Bool = false, isHidden: Bool = false) async -> Result<CreatedGroup, AdminError> {
        let trimmedRelay = Self.normalizeRelay(relayUrl)

        // Optimistic local insert + subscribe.
        let optimisticRoom = repository.addGroup(relayUrl: trimmedRelay, groupId: groupId, name: name)
        await ensureRelayAndSubscribe(relayUrl: trimmedRelay, groupId: groupId)

        // Send kind 9007 (create-group).
        do {
            let create = try await Signer.sign(keypair: keypair, kind: Nip29.kindCreateGroup,
                                               tags: [["h", groupId]], content: "")
            var result = await send(create, to: trimmedRelay)
            if result == .timeout {
                unansweredRooms.insert(groupId)
                // The same event again: a relay that already has it says so ("duplicate:").
                result = await send(create, to: trimmedRelay)
            }
            if var error = Self.problem(result) {
                // Only a yes or "duplicate:" settles an earlier try without an answer.
                if unansweredRooms.contains(groupId) { error = .timeout }
                repository.removeGroup(relayUrl: trimmedRelay, groupId: groupId)
                await unsubscribeFromGroup(relayUrl: trimmedRelay, groupId: groupId)
                lastAdminError = error
                return .failure(error)
            }
        } catch {
            repository.removeGroup(relayUrl: trimmedRelay, groupId: groupId)
            await unsubscribeFromGroup(relayUrl: trimmedRelay, groupId: groupId)
            return .failure(.network)
        }

        unansweredRooms.remove(groupId)
        var settingsError: AdminError?

        // If any flag set, follow up with kind 9002 after a short delay to let the relay
        // bootstrap the group's metadata event (mirrors Android's 1.5s delay).
        if isPrivate || isClosed || isRestricted || isHidden || !name.isEmpty {
            try? await Task.sleep(for: .milliseconds(1500))
            if case .failure(let error) = await updateMetadataOnRelay(
                relayUrl: trimmedRelay, groupId: groupId,
                name: name, isPrivate: isPrivate, isClosed: isClosed,
                isRestricted: isRestricted, isHidden: isHidden) {
                settingsError = error
            }
        }

        await publishGroupList()
        return .success(CreatedGroup(room: optimisticRoom, settingsError: settingsError))
    }

    // MARK: - Join

    func joinGroup(inviteLink: String) async -> Result<Void, JoinError> {
        guard let parsed = Nip29.parseInviteLink(inviteLink) else {
            lastJoinError = .invalidLink
            return .failure(.invalidLink)
        }
        return await joinGroup(relayUrl: parsed.relayUrl, groupId: parsed.groupId, code: parsed.code)
    }

    func joinGroup(relayUrl: String, groupId: String, code: String? = nil) async -> Result<Void, JoinError> {
        let normalized = Self.normalizeRelay(relayUrl)
        if let existing = repository.getRoom(relayUrl: normalized, groupId: groupId), !existing.messages.isEmpty {
            return .success(())
        }
        isJoining = true
        defer { isJoining = false }
        relaysOfJoins.append(normalized)
        await pool.ensureRelay(normalized, keypair: keypair)

        let event: NostrEvent
        do { event = try await Signer.sign(keypair: keypair, kind: Nip29.kindJoinRequest,
                                           tags: Nip29.buildJoinRequestTags(groupId: groupId, inviteCode: code),
                                           content: "") }
        catch {
            lastJoinError = .network
            endJoin(on: normalized)
            await releaseRelayIfUnused(normalized)
            return .failure(.network)
        }

        let result = await send(event, to: normalized)
        // From here to the added room nothing else can run.
        endJoin(on: normalized)
        switch result {
        case .ok, .duplicate:
            await commitJoin(relayUrl: normalized, groupId: groupId)
            return .success(())
        case .timeout:
            // Trying again is safe: a relay that did take it answers "duplicate:".
            lastJoinError = .timeout
            await releaseRelayIfUnused(normalized)
            return .failure(.timeout)
        case .rejected(let msg):
            // Some private relays reply with `auth-required:` as a rejection text — covered above.
            lastJoinError = .rejected(message: msg)
            // If we held a relay open just for this attempt, release it.
            await releaseRelayIfUnused(normalized)
            return .failure(.rejected(message: msg))
        case .authRequired:
            lastJoinError = .authRequired
            await releaseRelayIfUnused(normalized)
            return .failure(.authRequired)
        case .network:
            lastJoinError = .network
            await releaseRelayIfUnused(normalized)
            return .failure(.network)
        }
    }

    /// Used when kind-10009 sync surfaces a group we don't yet know about (other-device join).
    func silentJoin(relayUrl: String, groupId: String, name: String? = nil) async {
        let normalized = Self.normalizeRelay(relayUrl)
        if repository.getRoom(relayUrl: normalized, groupId: groupId) != nil { return }
        _ = repository.addGroup(relayUrl: normalized, groupId: groupId, name: name)
        await ensureRelayAndSubscribe(relayUrl: normalized, groupId: groupId)
    }

    private func commitJoin(relayUrl: String, groupId: String) async {
        _ = repository.addGroup(relayUrl: relayUrl, groupId: groupId)
        subscribeToGroup(relayUrl: relayUrl, groupId: groupId)
        await publishGroupList()
        // Re-fire REQs after 2s to handle relays that closed pre-membership REQs
        // with `restricted: not a member`. The connection stays: by now it may be another account's.
        try? await Task.sleep(for: .seconds(2))
        // The room was left, or this account isn't on screen any more.
        guard subIds["\(relayUrl)|\(groupId)"] != nil else { return }
        await endSubscriptions(relayUrl: relayUrl, groupId: groupId)
        subscribeToGroup(relayUrl: relayUrl, groupId: groupId)
    }

    private func endJoin(on relayUrl: String) {
        if let index = relaysOfJoins.firstIndex(of: relayUrl) { relaysOfJoins.remove(at: index) }
    }

    private func releaseRelayIfUnused(_ relayUrl: String) async {
        let stillUsed = repository.joinedGroups.contains { $0.relayUrl == relayUrl } || relaysOfJoins.contains(relayUrl)
        if !stillUsed { await pool.releaseRelay(relayUrl, ownedBy: keypair.pubkey) }
    }

    // MARK: - Leave / delete

    /// On failure the room stays: the relay still has this account as a member.
    func leaveGroup(relayUrl: String, groupId: String) async -> Result<Void, AdminError> {
        // A watch-only account can't ask the relay, so it only takes the room off this phone.
        if !keypair.isWatchOnly {
            guard let event = try? await Signer.sign(keypair: keypair, kind: Nip29.kindLeaveRequest,
                                                     tags: [["h", groupId]], content: "") else {
                return .failure(.network)
            }
            if let error = Self.problem(await send(event, to: relayUrl)) {
                // Pantry's answer when the room was deleted or an admin removed you: nothing to leave.
                // After any other refusal, Room info offers to take the room off the list.
                guard case .rejected(let message) = error,
                      message.lowercased().contains("not a member") else { return .failure(error) }
            }
        }
        await removeFromList(relayUrl: relayUrl, groupId: groupId)
        return .success(())
    }

    /// Takes the room off this account's list without asking its relay, which may be gone for good.
    func removeFromList(relayUrl: String, groupId: String) async {
        repository.removeGroup(relayUrl: relayUrl, groupId: groupId)
        await unsubscribeFromGroup(relayUrl: relayUrl, groupId: groupId)
        await publishGroupList()
    }

    /// The room leaves the phone only when the relay says it's deleted.
    func deleteGroup(relayUrl: String, groupId: String) async -> Result<Void, AdminError> {
        guard let event = try? await Signer.sign(keypair: keypair, kind: Nip29.kindDeleteGroup,
                                                 tags: [["h", groupId]], content: "") else {
            return .failure(.network)
        }
        if let error = Self.problem(await send(event, to: relayUrl)) {
            return .failure(error)
        }
        await removeFromList(relayUrl: relayUrl, groupId: groupId)
        return .success(())
    }

    // MARK: - Admin actions

    func updateMetadataOnRelay(relayUrl: String, groupId: String,
                               name: String? = nil, about: String? = nil, picture: String? = nil,
                               isPrivate: Bool? = nil, isClosed: Bool? = nil,
                               isRestricted: Bool? = nil, isHidden: Bool? = nil) async -> Result<Void, AdminError> {
        let tags = Nip29.buildEditMetadataTags(groupId: groupId,
                                               name: name, about: about, picture: picture,
                                               isPrivate: isPrivate, isClosed: isClosed,
                                               isRestricted: isRestricted, isHidden: isHidden)
        guard let event = try? await Signer.sign(keypair: keypair, kind: Nip29.kindEditMetadata,
                                                 tags: tags, content: "") else {
            return .failure(.network)
        }
        return await runAdmin(event: event, relayUrl: relayUrl, groupId: groupId)
    }

    func createInvite(relayUrl: String, groupId: String) async -> Result<String, AdminError> {
        let code = Nip29.generateInviteCode()
        guard let event = try? await Signer.sign(keypair: keypair, kind: Nip29.kindCreateInvite,
                                                 tags: [["h", groupId], ["code", code]], content: "") else {
            return .failure(.network)
        }
        let res = await runAdmin(event: event, relayUrl: relayUrl, groupId: groupId)
        switch res {
        case .success: return .success(code)
        case .failure(let e): return .failure(e)
        }
    }

    // The admin events sign through `Signer.sign`, the same route
    // `GroupRoomViewModel.sendMessage` and the reactions take, instead of the
    // `Nip29.build*` helpers, so they work for local and NIP-46 remote-signer
    // accounts alike (`Signer` throws `localKeyMissing` for a watch-only
    // account, so the room UI offers moderation only to accounts that can sign
    // — `GroupRoomViewModel.canModerate`). Tag shapes match the builders:
    // `["h", group]` then `["p", target, roles…]`.

    func putUser(relayUrl: String, groupId: String, targetPubkey: String,
                 roles: [String] = []) async -> Result<Void, AdminError> {
        await runAdmin(kind: Nip29.kindPutUser,
                       tags: [["h", groupId], ["p", targetPubkey] + roles],
                       relayUrl: relayUrl, groupId: groupId)
    }

    func removeUser(relayUrl: String, groupId: String, targetPubkey: String) async -> Result<Void, AdminError> {
        await runAdmin(kind: Nip29.kindRemoveUser,
                       tags: [["h", groupId], ["p", targetPubkey]],
                       relayUrl: relayUrl, groupId: groupId)
    }

    private func runAdmin(kind: Int, tags: [[String]], relayUrl: String, groupId: String) async -> Result<Void, AdminError> {
        let event: NostrEvent
        do {
            event = try await Signer.sign(keypair: keypair, kind: kind, tags: tags, content: "")
        } catch {
            lastAdminError = .notAuthenticated
            return .failure(.notAuthenticated)
        }
        return await runAdmin(event: event, relayUrl: relayUrl, groupId: groupId)
    }

    private func runAdmin(event: NostrEvent, relayUrl: String, groupId: String) async -> Result<Void, AdminError> {
        let error = Self.problem(await send(event, to: relayUrl))
        if error == nil || error == .timeout {
            // It worked, or it may have. Pantry doesn't send its new lists by itself, so ask what it holds now.
            let ids = ["meta", "admins", "members"].map { Self.subId($0, groupId: groupId) }
            await pool.askAgain(relayUrl: relayUrl, subIds: ids)
        }
        guard let error else { return .success(()) }
        lastAdminError = error
        return .failure(error)
    }

    private func send(_ event: NostrEvent, to relayUrl: String) async -> GroupRelayPool.PublishResult {
        await pool.publishWithAuthRetry(event, to: relayUrl, publishTimeout: answerTimeout)
    }

    /// Nil only when the relay took the change. No answer means unknown, never done.
    private static func problem(_ result: GroupRelayPool.PublishResult) -> AdminError? {
        switch result {
        case .ok, .duplicate: return nil
        case .rejected(let message): return .rejected(message: message)
        case .authRequired: return .notAuthenticated
        case .timeout: return .timeout
        case .network: return .network
        }
    }

    // MARK: - Group preview / discovery

    func fetchGroupPreview(relayUrl: String, groupId: String) async -> GroupPreview? {
        let normalized = Self.normalizeRelay(relayUrl)
        let metaFilter = NostrFilter(kinds: [Nip29.kindGroupMetadata], dTags: [groupId])
        let memFilter = NostrFilter(kinds: [Nip29.kindGroupMembers], dTags: [groupId])
        async let metaEvents = RelayPool.query(relays: [normalized], filter: metaFilter, timeout: 6)
        async let memEvents  = RelayPool.query(relays: [normalized], filter: memFilter, timeout: 6)
        let (m, mem) = await (metaEvents, memEvents)
        let metadata = m.first.flatMap { Nip29.parseGroupMetadata($0) }
        let members = mem.first.map { Nip29.parseGroupMembers($0) } ?? []
        if metadata == nil && members.isEmpty { return nil }
        return GroupPreview(metadata: metadata, members: members)
    }

    func discoverGroups() async -> [DiscoveredGroup] {
        let joinedRelays = Set(repository.joinedGroups.map { $0.relayUrl })
        var relayList = [Nip29.defaultGroupRelay]
        relayList.append(contentsOf: joinedRelays)
        relayList = Array(Set(relayList))
        let metaFilter = NostrFilter(kinds: [Nip29.kindGroupMetadata], limit: 200)
        let memFilter = NostrFilter(kinds: [Nip29.kindGroupMembers], limit: 200)

        var byKey: [String: (relay: String, meta: GroupMetadata?, count: Int)] = [:]
        for relay in relayList {
            async let metas = RelayPool.query(relays: [relay], filter: metaFilter, timeout: 6)
            async let mems  = RelayPool.query(relays: [relay], filter: memFilter, timeout: 6)
            let (mList, memList) = await (metas, mems)
            for m in mList {
                guard let metadata = Nip29.parseGroupMetadata(m), !metadata.isHidden else { continue }
                let key = "\(relay)|\(metadata.groupId)"
                var entry = byKey[key] ?? (relay, nil, 0)
                entry.meta = metadata
                byKey[key] = entry
            }
            for m in memList {
                guard let groupId = m.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] else { continue }
                let count = Nip29.parseGroupMembers(m).count
                let key = "\(relay)|\(groupId)"
                var entry = byKey[key] ?? (relay, nil, 0)
                entry.count = max(entry.count, count)
                byKey[key] = entry
            }
        }

        let joinedKeys = Set(repository.joinedGroups.map { "\($0.relayUrl)|\($0.groupId)" })
        return byKey.compactMap { (key, entry) -> DiscoveredGroup? in
            guard let metadata = entry.meta, !joinedKeys.contains(key) else { return nil }
            return DiscoveredGroup(relayUrl: entry.relay, metadata: metadata, memberCount: entry.count)
        }.sorted { $0.memberCount > $1.memberCount }
    }

    // MARK: - kind-10009 publish/sync

    func publishGroupList() async {
        let entries: [Nip51Groups.SimpleGroupEntry] = repository.joinedGroups.map {
            Nip51Groups.SimpleGroupEntry(groupId: $0.groupId, relayUrl: $0.relayUrl, name: $0.metadata?.name)
        }
        let tags = Nip51Groups.buildTags(from: entries)
        guard let event = try? await Signer.sign(keypair: keypair,
                                                 kind: Nip51Groups.kindSimpleGroups,
                                                 tags: tags, content: "") else { return }

        // Publish to: known group relays + default group relay + indexers (best-effort).
        var targets = Set<String>(Self.listLookupRelays)
        targets.insert(Nip29.defaultGroupRelay)
        for room in repository.joinedGroups { targets.insert(room.relayUrl) }
        // Top write relays from the score board.
        if let board = RelayScoreBoard.load(pubkey: keypair.pubkey) {
            for entry in board.scoredRelays.prefix(10) { targets.insert(entry.url) }
        }
        await sendList(event, Array(targets))
    }

    private func syncFromRemoteGroupList() async {
        let filter = NostrFilter(kinds: [Nip51Groups.kindSimpleGroups],
                                 authors: [keypair.pubkey], limit: 1)
        let events = await RelayPool.query(relays: Self.listLookupRelays, filter: filter, timeout: 6)
        guard let latest = events.max(by: { $0.createdAt < $1.createdAt }) else { return }
        let entries = Nip51Groups.parse(latest)
        for entry in entries {
            if repository.getRoom(relayUrl: entry.relayUrl, groupId: entry.groupId) == nil {
                await silentJoin(relayUrl: entry.relayUrl, groupId: entry.groupId, name: entry.name)
            }
        }
    }

    // MARK: - Profiles

    /// Cache of profiles already in flight so we don't double-query.
    @ObservationIgnored private var profileFetchInFlight: Set<String> = []

    /// Fetch a kind-0 for `pubkey` from indexer relays if we don't already have one cached.
    /// Triggers a UI refresh of `repository.joinedGroups` (no-op if profile already known).
    func requestProfileIfNeeded(_ pubkey: String) async {
        if ProfileRepository.shared.get(pubkey) != nil { return }
        if profileFetchInFlight.contains(pubkey) { return }
        profileFetchInFlight.insert(pubkey)
        defer { profileFetchInFlight.remove(pubkey) }
        let filter = NostrFilter(kinds: [0], authors: [pubkey], limit: 5)
        let events = await RelayPool.query(relays: Self.listLookupRelays, filter: filter, timeout: 6)
        if let best = CheckedEvents.newest(events, kind: 0, by: pubkey) {
            _ = ProfileRepository.shared.updateFromEvent(best)
        }
    }

    // MARK: - Helpers

    static func normalizeRelay(_ url: String) -> String {
        var s = url.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        while s.hasSuffix("/") { s.removeLast() }
        if !s.hasPrefix("wss://") && !s.hasPrefix("ws://") { s = "wss://" + s }
        return s
    }
}

