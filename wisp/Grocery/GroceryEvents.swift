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

/// Encrypting, decrypting and signing as one account, replaceable in tests.
nonisolated struct GroceryCrypto {
    var encrypt: (Keypair, String) async throws -> String
    /// Throws `MealPlanCrypto.SignerRefused` when the signer app refused or didn't answer.
    var decrypt: (Keypair, String) async throws -> String
    var sign: (_ keypair: Keypair, _ kind: Int, _ tags: [[String]], _ content: String, _ createdAt: Int) async throws -> NostrEvent

    static let signer = GroceryCrypto(
        encrypt: MealPlanCrypto.signer.encrypt,
        decrypt: MealPlanCrypto.signer.decrypt,
        sign: { keypair, kind, tags, content, createdAt in
            try await Signer.sign(keypair: keypair, kind: kind, tags: tags, content: content, createdAt: createdAt)
        }
    )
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

    static func address(of listId: String, author: String) -> String { "\(kind):\(author):\(dTagPrefix)\(listId)" }

    /// The lists `event` asks relays to delete (NIP-09). Empty unless `author` signed it.
    static func deletedLists(in event: NostrEvent, author: String) -> [String] {
        guard event.kind == Nip09.kindDeletion, event.pubkey == author else { return [] }
        let prefix = address(of: "", author: author)
        return event.tags.compactMap { tag in
            guard tag.count >= 2, tag[0] == "a", WebText.hasPrefix(tag[1], prefix) else { return nil }
            let id = String(tag[1].unicodeScalars.dropFirst(prefix.unicodeScalars.count))
            return id.isEmpty ? nil : id
        }
    }

    /// Encrypt and sign `list`, dated `list.updatedAt`; call `stampedForPublish` first.
    /// Signs as `keypair`, whichever account is active by then.
    ///
    /// `check` runs before encrypting, before signing and before returning, since a
    /// signer app can take minutes. It throws to stop.
    static func make(_ list: GroceryList, keypair: Keypair, crypto: GroceryCrypto = .signer,
                     check: () throws -> Void = {}) async throws -> NostrEvent {
        guard !list.id.isEmpty else { throw EventError.invalidId }
        try check()
        let content = try await crypto.encrypt(keypair, list.serialized())
        try check()
        let event = try await crypto.sign(keypair, kind, tags(for: list.id), content, list.updatedAt)
        try check()
        return event
    }

    /// Like `open`, with a signer's refusal as `.notUnlocked` too.
    static func read(_ event: NostrEvent, keypair: Keypair) async throws -> GroceryReadResult {
        do {
            return try await open(event, keypair: keypair)
        } catch is MealPlanCrypto.SignerRefused {
            return .notUnlocked("The signer didn't unlock it")
        }
    }

    /// Decrypt and read one event. Throws only for cancellation and
    /// `MealPlanCrypto.SignerRefused`, after which asking again may help.
    static func open(_ event: NostrEvent, keypair: Keypair, crypto: GroceryCrypto = .signer) async throws -> GroceryReadResult {
        guard let id = listId(of: event), event.pubkey == keypair.pubkey, !event.content.isEmpty else {
            return .notReadable
        }
        let plaintext: String
        do {
            plaintext = try await decrypt(event.content, keypair: keypair, crypto: crypto)
        } catch let error as CancellationError {
            throw error
        } catch let error as MealPlanCrypto.SignerRefused {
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
    static func makeDeletion(listId: String, eventId: String?, createdAt: Int, keypair: Keypair,
                             crypto: GroceryCrypto = .signer) async throws -> NostrEvent {
        guard !listId.isEmpty else { throw EventError.invalidId }
        var tags = Nip09.deletionTagsForAddressable(kind: kind, pubkey: keypair.pubkey, dTag: dTagPrefix + listId)
        if let eventId { tags.append(["e", eventId]) }
        return try await crypto.sign(keypair, Nip09.kindDeletion, tags, deletionContent, createdAt)
    }

    /// Old web versions saved lists with NIP-04. Reading those needs the key on this
    /// phone: `Signer` refuses them for a remote signer without asking it.
    private static func decrypt(_ content: String, keypair: Keypair, crypto: GroceryCrypto) async throws -> String {
        if content.contains("?iv="),
           let privkey = Hex.decode(keypair.privkey), privkey.count == 32,
           let pubkey = Hex.decode(keypair.pubkey), pubkey.count == 32 {
            let secret = try Nip04.sharedSecret(privkey32: privkey, peerXonlyPubkey32: pubkey)
            return try Nip04.decrypt(content, sharedSecret: secret)
        }
        return try await crypto.decrypt(keypair, content)
    }
}
