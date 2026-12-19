import Foundation

/// What reading one grocery event gave. A list that can't be read is locked: never
/// shown as empty, and never saved over.
nonisolated enum GroceryReadResult: Equatable {
    case open(GroceryList)
    /// The content couldn't be decrypted, for example because the signer refused.
    case notUnlocked(String)
    /// Decrypted, but not a list this version can read.
    case notReadable
}

/// The grocery-list event: kind 30078, d-tag `grocery-{id}`, content NIP-44 encrypted
/// to the user's own key. Port of Android `nostr/GroceryEvents.kt` and web
/// `groceryService.ts`; see web `docs/grocery-contract.md`.
nonisolated enum GroceryEvents {

    static let kind = 30078
    static let dTagPrefix = "grocery-"
    static let deletionContent = "Deleted grocery list"

    enum EventError: Error, Equatable { case invalidId }

    /// `d` and `client`, and nothing else. Web and Android also write a visible `a` tag
    /// for each recipe for now. iOS never does, because they show anyone which recipes
    /// a list uses. Don't add them.
    static func tags(for listId: String) -> [[String]] {
        [["d", dTagPrefix + listId], ["client", "Zap Cooking"]]
    }

    /// The list's id, or nil for any other record. Plans and backups share the kind, so
    /// check this before decrypting anything.
    static func listId(of event: NostrEvent) -> String? {
        guard event.kind == kind,
              let dTag = event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1],
              WebText.hasPrefix(dTag, dTagPrefix) else { return nil }
        let id = String(dTag.unicodeScalars.dropFirst(dTagPrefix.unicodeScalars.count))
        return id.isEmpty ? nil : id
    }

    /// Encrypt and sign `list`, dated `list.updatedAt`; call `stampedForPublish` first.
    /// Signs as `keypair`, whichever account is active by then.
    static func make(_ list: GroceryList, keypair: Keypair) async throws -> NostrEvent {
        guard !list.id.isEmpty else { throw EventError.invalidId }
        let content = try await Signer.nip44Encrypt(
            keypair: keypair, peerPubkey: keypair.pubkey, plaintext: list.serialized()
        )
        return try await Signer.sign(
            keypair: keypair, kind: kind, tags: tags(for: list.id), content: content, createdAt: list.updatedAt
        )
    }

    /// Decrypt and read one event. Only cancellation throws.
    static func read(_ event: NostrEvent, keypair: Keypair) async throws -> GroceryReadResult {
        guard let id = listId(of: event), event.pubkey == keypair.pubkey, !event.content.isEmpty else {
            return .notReadable
        }
        let plaintext: String
        do {
            plaintext = try await decrypt(event.content, keypair: keypair)
        } catch let error as CancellationError {
            throw error
        } catch {
            return .notUnlocked(String(describing: error))
        }
        guard let list = GroceryList.parse(plaintext, id: id, tags: event.tags, eventDate: event.createdAt) else {
            return .notReadable
        }
        return .open(list)
    }

    /// NIP-09 deletion of a list. `createdAt` must be no earlier than the newest version
    /// (contract rule 6), or relays keep it.
    static func makeDeletion(listId: String, eventId: String?, createdAt: Int, keypair: Keypair) async throws -> NostrEvent {
        guard !listId.isEmpty else { throw EventError.invalidId }
        var tags = Nip09.deletionTagsForAddressable(kind: kind, pubkey: keypair.pubkey, dTag: dTagPrefix + listId)
        if let eventId { tags.append(["e", eventId]) }
        return try await Signer.sign(
            keypair: keypair, kind: Nip09.kindDeletion, tags: tags, content: deletionContent, createdAt: createdAt
        )
    }

    /// Old web versions saved lists with NIP-04. Reading those needs the key on this
    /// phone: `Signer` refuses them for a remote signer without asking it.
    private static func decrypt(_ content: String, keypair: Keypair) async throws -> String {
        if content.contains("?iv="),
           let privkey = Hex.decode(keypair.privkey), privkey.count == 32,
           let pubkey = Hex.decode(keypair.pubkey), pubkey.count == 32 {
            let secret = try Nip04.sharedSecret(privkey32: privkey, peerXonlyPubkey32: pubkey)
            return try Nip04.decrypt(content, sharedSecret: secret)
        }
        return try await Signer.nip44Decrypt(keypair: keypair, peerPubkey: keypair.pubkey, payload: content)
    }
}
