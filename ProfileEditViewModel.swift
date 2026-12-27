import Foundation
import Observation
import PhotosUI
import SwiftUI

/// Backs the "Edit Profile" sheet shown from the active user's own profile.
///
/// On `start()` we re-fetch the latest kind-0 from the indexer set + the user's
/// write relays so the merge baseline matches what's on the network — not just
/// what's in our local cache. Save merges the editable fields onto the existing
/// content JSON (preserving any keys this client doesn't model, e.g. `website`),
/// keeps the existing tag list (so NIP-30 `:shortcode:` `emoji` tags carry over),
/// signs a new kind-0, and republishes to the user's write relays plus the top
/// score-board entries.
@Observable
@MainActor
final class ProfileEditViewModel {
    let keypair: Keypair

    // Form fields
    var displayName: String = ""
    var name: String = ""
    var about: String = ""
    var picture: String = ""
    var banner: String = ""
    var nip05: String = ""
    var lud16: String = ""

    // Pending media uploads
    var pictureItem: PhotosPickerItem?
    var bannerItem: PhotosPickerItem?
    /// Local preview bytes shown while the user is choosing/uploading. Cleared
    /// once the upload finishes and the URL field is populated.
    var picturePreview: Data?
    var bannerPreview: Data?

    var isLoading: Bool = false
    var isSaving: Bool = false
    var uploadStatus: String?
    var lastError: String?

    /// Whether `start()` fetched a kind-0 to merge onto. Callers that change
    /// a single field programmatically (e.g. the Lightning-address → `lud16`
    /// sync) must refuse to publish without it — merging onto an empty
    /// baseline would ship a kind-0 holding only their field.
    private(set) var hasNetworkBaseline: Bool = false

    @ObservationIgnored private var existingTags: [[String]] = []
    @ObservationIgnored private var existingJson: [String: Any] = [:]
    /// Whether any relay answered the last kind-0 fetch, even with nothing.
    @ObservationIgnored private var relaysAnswered = false
    /// The form as it was filled in, to tell which fields the user changed.
    @ObservationIgnored private var loadedFields: [String: String] = [:]
    @ObservationIgnored private var blossomServers: [String] = [BlossomServerList.defaultServer]

    private static let indexerRelays = RelayDefaults.indexers

    init(keypair: Keypair) {
        self.keypair = keypair
        // Seed the form from the cached profile so the sheet has something to show
        // before the network fetch lands. `start()` overwrites with the network
        // copy if it's newer.
        if let cached = ProfileRepository.shared.get(keypair.pubkey) {
            applyProfile(cached)
        }
    }

    func start() async {
        isLoading = true
        defer { isLoading = false }

        async let baseline = loadBaseline()
        async let _ = refreshBlossomServers()

        // Not while saving: the changes being saved are read from the form.
        if let best = await baseline,
           let updated = ProfileRepository.shared.updateFromEvent(best),
           !isSaving {
            applyProfile(updated)
        }
    }

    /// Fetch the newest kind-0 for `save()` to merge onto.
    @discardableResult
    private func loadBaseline(waitForAllRelays: Bool = false) async -> NostrEvent? {
        let reply = await RelayPool.queryReportingAuth(
            relays: Self.indexerRelays,
            filter: NostrFilter(kinds: [0], authors: [keypair.pubkey], limit: 5),
            timeout: 8,
            waitForAllRelays: waitForAllRelays,
            reconnectNow: true
        )
        relaysAnswered = reply.relaysResponded > 0
        guard let best = reply.events.filter({ $0.kind == 0 }).max(by: { $0.createdAt < $1.createdAt }),
              let data = best.content.data(using: .utf8),
              var json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        // The relays can be behind this device, e.g. right after a save. Then
        // the fields this app knows come from its own, newer copy.
        if best.createdAt < ProfileRepository.shared.storedCreatedAt(keypair.pubkey),
           let cached = ProfileRepository.shared.get(keypair.pubkey) {
            for (key, value) in Self.fields(of: cached) { Self.applyField(&json, key: key, value: value) }
        }
        existingTags = best.tags
        existingJson = json
        hasNetworkBaseline = true
        return best
    }

    private func refreshBlossomServers() async {
        let cached = BlossomServerList.cached(for: keypair.pubkey)
        if !cached.isEmpty { blossomServers = cached }
        let fresh = await BlossomServerList.refresh(for: keypair.pubkey)
        if !fresh.isEmpty { blossomServers = fresh }
    }

    private func applyProfile(_ p: ProfileData) {
        displayName = p.displayName ?? ""
        name = p.name ?? ""
        about = p.about ?? ""
        picture = p.picture ?? ""
        banner = p.banner ?? ""
        nip05 = p.nip05 ?? ""
        lud16 = p.lud16 ?? ""
        loadedFields = editedFields
    }

    private var editedFields: [String: String] {
        [
            "display_name": displayName, "name": name, "about": about,
            "picture": picture, "banner": banner, "nip05": nip05, "lud16": lud16,
        ]
    }

    private static func fields(of p: ProfileData) -> [String: String] {
        [
            "display_name": p.displayName ?? "", "name": p.name ?? "", "about": p.about ?? "",
            "picture": p.picture ?? "", "banner": p.banner ?? "", "nip05": p.nip05 ?? "", "lud16": p.lud16 ?? "",
        ]
    }

    // MARK: - Image pickers

    func handlePicturePick(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        await uploadPicked(item, for: .picture)
    }

    func handleBannerPick(_ item: PhotosPickerItem?) async {
        guard let item else { return }
        await uploadPicked(item, for: .banner)
    }

    private enum Slot { case picture, banner }

    private func uploadPicked(_ item: PhotosPickerItem, for slot: Slot) async {
        do {
            let picked = try await MediaPicker.load(item)
            guard !picked.isVideo else {
                lastError = "Pick an image, not a video."
                return
            }
            switch slot {
            case .picture: picturePreview = picked.data
            case .banner: bannerPreview = picked.data
            }
            uploadStatus = slot == .picture ? "Uploading photo…" : "Uploading banner…"
            defer { uploadStatus = nil }

            let compressed = try MediaCompressor.compressImage(data: picked.data, mime: picked.mime)
            let result = try await BlossomClient.upload(
                bytes: compressed.data,
                mime: compressed.mime,
                servers: blossomServers,
                keypair: keypair
            )
            switch slot {
            case .picture:
                picture = result.url
                picturePreview = nil
            case .banner:
                banner = result.url
                bannerPreview = nil
            }
        } catch {
            lastError = error is PhotoLocationCleaner.Uncleanable
                ? PhotoLocationCleaner.Uncleanable.message
                : "Upload failed: \(error.localizedDescription)"
            switch slot {
            case .picture: picturePreview = nil
            case .banner: bannerPreview = nil
            }
        }
    }

    // MARK: - Save

    /// Build, sign, and publish the merged kind-0. Returns the updated
    /// `ProfileData` so the caller can refresh its header binding.
    @discardableResult
    func save() async -> ProfileData? {
        isSaving = true
        defer { isSaving = false }

        let edited = editedFields
        if !hasNetworkBaseline { await loadBaseline(waitForAllRelays: true) }
        // Without the current profile, publishing would erase everything the
        // user didn't just type. The exception is an account with none: this
        // device never saw one, and the relays answered that they have none.
        let hasNoProfile = relaysAnswered && ProfileRepository.shared.storedCreatedAt(keypair.pubkey) == 0
        guard hasNetworkBaseline || hasNoProfile else {
            lastError = "Couldn't load your current profile, so nothing was changed. Check your connection and try again."
            return nil
        }
        let merged = Self.merge(edited, loadedFields, onto: existingJson)

        guard let contentData = try? JSONSerialization.data(withJSONObject: merged, options: [.sortedKeys]),
              let content = String(data: contentData, encoding: .utf8) else {
            lastError = "Failed to encode profile JSON."
            return nil
        }

        // Carry forward tags except the previous client tag — we'll re-append a
        // fresh one if the user has it enabled.
        var tags = existingTags.filter { $0.first != "client" }
        if let clientTag = NostrEvent.clientTagIfEnabled() {
            tags.append(clientTag)
        }

        let event: NostrEvent
        do {
            // Dated after the profile it edits: one restored by Data Recovery
            // can be dated in the future (past a clobber from a fast clock),
            // and an earlier edit would lose to it on relays and here.
            event = try await Signer.sign(
                keypair: keypair,
                kind: 0,
                tags: tags,
                content: content,
                createdAt: max(NostrClock.now(), ProfileRepository.shared.storedCreatedAt(keypair.pubkey) + 1)
            )
        } catch {
            lastError = "Signing failed: \(error.localizedDescription)"
            return nil
        }

        let relays = await publishRelays()
        guard !relays.isEmpty else {
            lastError = "No relays to publish to."
            return nil
        }

        let succeeded = await RelayPool.publish(event: event, to: relays, timeout: 10)
        guard !succeeded.isEmpty else {
            lastError = "Publish failed — no relay accepted the update."
            return nil
        }

        let updated = ProfileRepository.shared.updateFromEvent(event)
        existingTags = event.tags
        existingJson = merged
        loadedFields = edited
        return updated
    }

    /// Apply the fields the user changed (`edited` differs from `loaded`) to a
    /// kind-0's JSON. Everything else stays as it was.
    ///
    /// The deprecated `displayName` key follows `display_name` when the profile
    /// has it, and is never added. Some clients read it first, so a stale copy
    /// would keep showing the old name. The web app does the same
    /// (`PROFILE_FIELD_ALIASES` in `ownKind0.ts`).
    static func merge(_ edited: [String: String], _ loaded: [String: String], onto json: [String: Any]) -> [String: Any] {
        var merged = json
        for (key, value) in edited where value != loaded[key, default: ""] {
            applyField(&merged, key: key, value: value)
            if key == "display_name", json["displayName"] != nil {
                applyField(&merged, key: "displayName", value: value)
            }
        }
        if merged["displayName"] != nil, let name = merged["display_name"] as? String, !name.isEmpty {
            merged["displayName"] = name
        }
        return merged
    }

    private static func applyField(_ dict: inout [String: Any], key: String, value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            dict.removeValue(forKey: key)
        } else {
            dict[key] = trimmed
        }
    }

    private func publishRelays() async -> [String] {
        var seen = Set<String>()
        var ordered: [String] = []
        let writes = await RelayListRepository.shared.getWriteRelays(keypair.pubkey)
        for url in writes where seen.insert(url).inserted {
            ordered.append(url)
        }
        if let board = RelayScoreBoard.load(pubkey: keypair.pubkey) {
            for entry in board.scoredRelays.prefix(5) where seen.insert(entry.url).inserted {
                ordered.append(entry.url)
            }
        }
        for url in Self.indexerRelays where seen.insert(url).inserted {
            ordered.append(url)
        }
        return ordered
    }
}
