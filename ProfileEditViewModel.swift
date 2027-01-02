import Foundation
import Observation
import PhotosUI
import SwiftUI

/// Backs the "Edit Profile" sheet shown from the active user's own profile.
///
/// On `start()` we re-fetch the latest kind-0 from the indexer set + the user's
/// write relays so the merge baseline matches what's on the network — not just
/// what's in our local cache. Nothing is saved until that has worked: only a kind-0
/// the user signed, or being sure that there is none, is a base to sign on. Save merges the editable fields onto the existing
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
    /// It's certain that no kind-0 is published, so there's nothing to merge onto.
    @ObservationIgnored private var hasNoProfile = false
    /// What the form showed before any typing. A field that still has it takes the network's
    /// value, also when that comes late.
    @ObservationIgnored private var shown: [ReferenceWritableKeyPath<ProfileEditViewModel, String>: String] = [:]

    @ObservationIgnored private var existingTags: [[String]] = []
    @ObservationIgnored private var existingJson: [String: Any] = [:]
    @ObservationIgnored private var blossomServers: [String] = [BlossomServerList.defaultServer]

    private static let indexerRelays = RelayDefaults.indexers
    static let notLoadedMessage =
        "We couldn't load your current profile, so your changes weren't saved. Check your connection and try again."
    static let supportEmail = "support@zap.cooking"
    static let cantReplaceMessage =
        "Your changes weren't saved. Your current profile is dated far in the future, so a new version can't replace it. "
        + "Trying again won't help. Please email \(supportEmail)."

    @ObservationIgnored private let profile: OwnEventReader
    @ObservationIgnored private let send: (_ event: NostrEvent, _ relays: [String]) async -> [String]

    init(
        keypair: Keypair, profile: OwnEventReader? = nil,
        send: @escaping (NostrEvent, [String]) async -> [String] = { await RelayPool.publish(event: $0, to: $1, timeout: 10) }
    ) {
        self.keypair = keypair
        self.profile = profile ?? OwnEventReader()
        self.send = send
        // Seed the form from the cached profile so the sheet has something to show
        // before the network fetch lands. `start()` overwrites with the network
        // copy if it's newer.
        // One saved without a check comes without its Lightning address.
        if let cached = ProfileRepository.shared.get(keypair.pubkey)
            ?? ProfileRepository.shared.persistedProfile(for: keypair.pubkey) {
            applyProfile(cached)
        }
    }

    func start() async {
        isLoading = true
        defer { isLoading = false }

        async let _ = refreshBlossomServers()
        await loadBaseline()
    }

    private func loadBaseline() async {
        switch await profile.read(0, keypair.pubkey) {
        case .failed: break
        case .none: hasNoProfile = true
        case .found(let best):
            hasNetworkBaseline = true
            existingTags = best.tags
            if let data = best.content.data(using: .utf8),
               let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                existingJson = json
            }
            if let updated = ProfileRepository.shared.updateFromEvent(best) {
                applyProfile(updated)
            }
        }
    }

    private func refreshBlossomServers() async {
        let cached = BlossomServerList.cached(for: keypair.pubkey)
        if !cached.isEmpty { blossomServers = cached }
        let fresh = await BlossomServerList.refresh(for: keypair.pubkey)
        if !fresh.isEmpty { blossomServers = fresh }
    }

    private func applyProfile(_ p: ProfileData) {
        fill(\.displayName, p.displayName)
        fill(\.name, p.name)
        fill(\.about, p.about)
        fill(\.picture, p.picture)
        fill(\.banner, p.banner)
        fill(\.nip05, p.nip05)
        fill(\.lud16, p.lud16)
    }

    /// Keeps what the user typed meanwhile.
    private func fill(_ field: ReferenceWritableKeyPath<ProfileEditViewModel, String>, _ value: String?) {
        guard self[keyPath: field] == shown[field, default: ""] else { return }
        self[keyPath: field] = value ?? ""
        shown[field] = value ?? ""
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

        lastError = nil
        if !hasNetworkBaseline, !hasNoProfile { await loadBaseline() }
        guard hasNetworkBaseline || hasNoProfile else {
            lastError = Self.notLoadedMessage
            return nil
        }

        var merged = existingJson
        applyField(&merged, key: "display_name", value: displayName)
        applyField(&merged, key: "name", value: name)
        applyField(&merged, key: "about", value: about)
        applyField(&merged, key: "picture", value: picture)
        applyField(&merged, key: "banner", value: banner)
        applyField(&merged, key: "nip05", value: nip05)
        applyField(&merged, key: "lud16", value: lud16)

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

        guard let createdAt = CheckedEvents.date(after: ProfileRepository.shared.storedCreatedAt(keypair.pubkey)) else {
            lastError = Self.cantReplaceMessage
            return nil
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
                createdAt: createdAt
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

        let succeeded = await send(event, relays)
        guard !succeeded.isEmpty else {
            lastError = "Publish failed — no relay accepted the update."
            return nil
        }

        let updated = ProfileRepository.shared.updateFromEvent(event)
        existingTags = event.tags
        existingJson = merged
        return updated
    }

    private func applyField(_ dict: inout [String: Any], key: String, value: String) {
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
