import Foundation
import Observation

/// View model for the "Drafts & Scheduled" screen.
///
/// Drafts are NIP-37 (kind 31234) addressable events on the user's write relays,
/// self-encrypted with NIP-44. Scheduled posts are events signed with a future
/// `created_at` and held by Zap Cooking's scheduler API (`ScheduleApi`,
/// `docs/schedule-contract.md` in zapcooking/frontend), which broadcasts them
/// at that time. The list is the account's rows there, so a post scheduled on
/// web or Android shows here too.
@Observable
@MainActor
final class DraftsViewModel {

    enum Tab: Hashable { case drafts, scheduled }

    let keypair: Keypair

    var drafts: [Nip37.Draft] = []
    /// Waiting to go out, next up first.
    private(set) var pendingPosts: [ScheduledPost] = []
    /// Gave up; shown under the pending ones with a plain explanation.
    private(set) var failedPosts: [ScheduledPost] = []
    /// Every row the Scheduled tab shows, in order.
    var scheduledPosts: [ScheduledPost] { pendingPosts + failedPosts }
    /// Why the pending list could not be loaded, when it could not.
    var scheduledLoadError: String?
    /// What happened to the last cancel that did not simply work.
    var scheduledNotice: String?
    /// Rows with a cancel in flight.
    private(set) var cancellingIds: Set<String> = []
    /// Test and harness seam; nil means `ScheduledPostsApi.live`.
    @ObservationIgnored var scheduledListing: (any ScheduledListing)?
    /// Where drafts are read from. Test and harness seam.
    @ObservationIgnored var draftRelays = DraftRelays.live
    /// Read by tests.
    @ObservationIgnored private(set) var sendingWaiting: Task<Void, Never>?
    @ObservationIgnored private var scheduledLoadGeneration = 0
    var isLoadingDrafts: Bool = false
    var isLoadingScheduled: Bool = false
    var selectedTab: Tab = .drafts
    var errorMessage: String?

    init(keypair: Keypair) {
        self.keypair = keypair
    }

    // MARK: - Drafts

    /// Fetch the newest version of each draft, decrypt it, and leave out the
    /// deleted ones.
    func loadDrafts() async {
        isLoadingDrafts = true
        errorMessage = nil
        defer { isLoadingDrafts = false }

        // What is only on this phone shows at once, connected or not.
        let me = keypair.pubkey
        func waiting() -> [Nip37.Draft] { WaitingDrafts.newest(me).values.filter { !$0.isDelete }.map(\.draft) }
        if drafts.isEmpty { drafts = Nip37.foldCopies(waiting()) }
        let copies = DraftCopies.all(me)
        let newest = DraftCopies.adding(copies, to: await draftRelays.newestWrappers(for: keypair), author: me)
        // Asked while the drafts are being decrypted.
        async let retracted = draftRelays.retractions(
            of: Set(newest.keys).union(WaitingDrafts.newest(me).keys).sorted(), keypair: keypair
        )

        guard Signer.canSign(keypair) else {
            _ = await retracted
            drafts = Nip37.foldCopies(waiting())
            errorMessage = "Couldn't derive draft encryption key."
            return
        }

        // Self-encrypted, so the peer is our own pubkey. Routed through `Signer`
        // so remote-signer (NIP-46) accounts decrypt via their signer app.
        var parsed: [Nip37.Draft] = []
        var deleted: [String] = []
        for (dTag, wrapper) in newest {
            if Nip37.isDeleted(wrapper) { deleted.append(dTag); continue }
            if Nip37.isExpired(wrapper), copies[dTag]?.id != wrapper.id { continue }
            guard let plaintext = try? await Signer.nip44Decrypt(
                keypair: keypair, peerPubkey: keypair.pubkey, payload: wrapper.content
            ) else { continue }
            guard let draft = Nip37.parseDraft(wrapper: wrapper, decryptedJSON: plaintext) else { continue }
            // How older versions of this app deleted a draft.
            if draft.isBlank { deleted.append(dTag); continue }
            parsed.append(draft)
        }

        // A version saved after the request brings the draft back.
        let gone = await retracted
        deleted += parsed.filter { $0.createdAt <= gone[$0.dTag] ?? 0 }.map(\.dTag)
        parsed.removeAll { $0.createdAt <= gone[$0.dTag] ?? 0 }
        DraftCopies.remove(deleted, me)
        for dTag in WaitingDrafts.newest(me).keys {
            WaitingDrafts.settle(dTag, with: newest[dTag], retractedAt: gone[dTag] ?? 0, me)
        }
        // What this phone has yet to send replaces the relays' version.
        let left = WaitingDrafts.newest(me)
        parsed.removeAll { left[$0.dTag] != nil }
        DraftCopies.keep(parsed.compactMap { newest[$0.dTag] }, me)
        parsed += waiting()
        let changedAt = newest.mapValues(\.createdAt).merging(gone, uniquingKeysWith: max)
            .merging(left.mapValues(\.createdAt), uniquingKeysWith: max)
        ComposeViewModel.forgetOutdatedAutosaves(newest: changedAt, pubkey: keypair.pubkey)
        drafts = Nip37.foldCopies(parsed)
        let relays = draftRelays, keypair = keypair
        sendingWaiting = Task { [weak self] in
            await relays.sendWaiting(for: keypair, askSigner: true, settled: true)
            guard let self else { return }
            let left = WaitingDrafts.newest(keypair.pubkey)
            for i in drafts.indices where drafts[i].isWaiting && left[drafts[i].dTag] == nil {
                drafts[i].isWaiting = false
            }
        }
    }

    /// Take the draft off the list, then delete it and its older copies on the
    /// relays. The composer's own copy goes too, or it would save the draft again.
    func deleteDraft(dTag: String) async {
        guard let draft = drafts.first(where: { $0.dTag == dTag }) else { return }
        drafts.removeAll { $0.dTag == dTag }
        let refs = [draft.ref] + draft.olderCopies
        ComposeViewModel.forgetAutosave(draftIds: Set(refs.map(\.dTag)), pubkey: keypair.pubkey)
        guard Signer.canSign(keypair) else { return }
        await draftRelays.delete(refs, keypair: keypair, retract: true)
    }

    // MARK: - Scheduled posts

    private var listing: any ScheduledListing { scheduledListing ?? ScheduledPostsApi.live }

    /// Load the account's pending and failed posts from the scheduler API,
    /// both at once. The pending ones are shown the moment they arrive; the
    /// failed ones join when theirs does, and if that request fails the
    /// pending list stands on its own. Nothing is cached between calls: every
    /// load is the server's current answer.
    func loadScheduledPosts() async {
        scheduledLoadGeneration += 1
        let generation = scheduledLoadGeneration
        isLoadingScheduled = true
        let listing = listing
        let keypair = keypair

        async let failedResult = listing.list(status: .failed, keypair: keypair)
        let pendingResult = await listing.list(status: .pending, keypair: keypair)
        // A newer load (a pull to refresh during this one) owns the screen.
        if generation == scheduledLoadGeneration {
            switch pendingResult {
            case .success(let posts):
                pendingPosts = ScheduledList.pendingOrder(posts)
                scheduledLoadError = nil
            case .failure(let failure):
                scheduledLoadError = ScheduledList.loadMessage(for: failure)
            }
            isLoadingScheduled = false
        }

        let failed = await failedResult
        guard generation == scheduledLoadGeneration else { return }
        // On an error the failed rows already on screen stay as they are.
        if case .success(let posts) = failed {
            failedPosts = ScheduledList.failedOrder(posts)
        }
    }

    /// Cancel a pending post. The row stays, marked as cancelling, until the
    /// server answers: it is removed only once the post really is cancelled.
    /// If it cannot be cancelled any more (it is being published, or already
    /// went out) the list says so and reloads to show what is true now.
    func cancelScheduledPost(id: String) async {
        guard !cancellingIds.contains(id) else { return }
        cancellingIds.insert(id)
        scheduledNotice = nil
        let result = await listing.cancel(id: id, keypair: keypair)
        cancellingIds.remove(id)

        switch result {
        case .success:
            pendingPosts.removeAll { $0.id == id }
        case .failure(let failure):
            scheduledNotice = failure.message
            switch failure {
            case .notCancellable, .notFound:
                // The row on screen is out of date: fetch what is true now.
                await loadScheduledPosts()
            default:
                break
            }
        }
    }
}
