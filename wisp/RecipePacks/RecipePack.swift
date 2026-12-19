import Foundation

/// A recipe's or a pack's address, `kind:author:id`, as written in an `a` tag.
nonisolated struct RecipeAddress: Hashable {
    static let packKind = 30004

    let kind: Int
    /// 64 lowercase hex characters.
    let author: String
    /// Exactly as written: it may hold colons, slashes or spaces at the ends.
    let dTag: String

    init(kind: Int, author: String, dTag: String) {
        self.kind = kind
        self.author = author
        self.dTag = dTag
    }

    /// Only the first two colons separate fields. Nil for another kind, an author
    /// that isn't a public key, or a blank ID.
    init?(_ raw: String, kind: Int) {
        let parts = raw.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 3, Int(parts[0]) == kind else { return nil }
        let author = parts[1].lowercased(), dTag = String(parts[2])
        guard author.utf8.count == 64, author.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              !dTag.allSatisfy(\.isWhitespace) else { return nil }
        self.init(kind: kind, author: author, dTag: dTag)
    }

    /// Where an event lives.
    init(of event: NostrEvent) {
        let dTag = event.tags.first { $0.count >= 2 && $0[0] == "d" }?[1]
        self.init(kind: event.kind, author: event.pubkey.lowercased(), dTag: dTag ?? "")
    }

    var text: String { "\(kind):\(author):\(dTag)" }

    /// Every different, usable address in an event's `a` tags, in order.
    static func list(in event: NostrEvent, kind: Int) -> [RecipeAddress] {
        var seen = Set<RecipeAddress>()
        return event.tags.compactMap { tag in
            guard tag.count >= 2, tag[0] == "a", let address = RecipeAddress(tag[1], kind: kind),
                  seen.insert(address).inserted else { return nil }
            return address
        }
    }
}

/// A recipe pack: a kind 30004 list of recipes by address. Same format as web
/// `recipePack.ts` and Android `Nip51PackFormat.kt`.
nonisolated struct RecipePack: Identifiable, Hashable {
    let event: NostrEvent
    let address: RecipeAddress
    let title: String
    let summary: String
    let image: URL?
    /// Each recipe once, in the pack's order, including ones this reader hides.
    let recipes: [RecipeAddress]

    var id: RecipeAddress { address }
    var author: String { address.author }

    /// Nil when the event isn't a pack with at least one recipe address. Call it on
    /// the newest version only: an author who emptied a pack doesn't want the older
    /// one back.
    init?(_ event: NostrEvent) {
        let address = RecipeAddress(of: event)
        let recipes = RecipeAddress.list(in: event, kind: RecipeParser.recipeKind)
        guard event.kind == RecipeAddress.packKind, Self.isPackID(address.dTag), !recipes.isEmpty else { return nil }
        func tag(_ name: String) -> String {
            (event.tags.first { $0.count >= 2 && $0[0] == name }?[1] ?? "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
        }
        self.event = event
        self.address = address
        self.recipes = recipes
        title = tag("title").isEmpty ? address.dTag : tag("title")
        summary = tag("description")
        image = tag("image").isEmpty ? nil : URL(string: tag("image"))
    }

    /// Our org key uses the same kind for web's Explore page lists (`explore-hero`).
    static func isPackID(_ dTag: String) -> Bool {
        !dTag.allSatisfy(\.isWhitespace) && !dTag.hasPrefix("explore-")
    }

    static let discoverTags = ["zap-cooking", "recipe-pack"]

    /// Listed in Discover. Relays return packs with either tag, so both are checked
    /// here.
    var isPublic: Bool {
        let tags = Set(event.tags.filter { $0.count >= 2 && $0[0] == "t" }.map { $0[1].lowercased() })
        return Self.discoverTags.allSatisfy(tags.contains)
    }

    static func == (a: RecipePack, b: RecipePack) -> Bool { a.address == b.address && a.event.id == b.event.id }

    func hash(into hasher: inout Hasher) {
        hasher.combine(address)
        hasher.combine(event.id)
    }

    /// The newest version at each address. Equal dates: the lowest event id.
    static func newest(_ events: [NostrEvent]) -> [RecipeAddress: NostrEvent] {
        var newest: [RecipeAddress: NostrEvent] = [:]
        for event in events {
            let address = RecipeAddress(of: event)
            if PlannerLogic.isNewer(event, than: newest[address]) { newest[address] = event }
        }
        return newest
    }
}

/// What this reader chose not to see. Read when showing, never when storing, so
/// undoing a mute works at once.
@MainActor
struct PackVisibility {
    var isMuted: (_ author: String) -> Bool
    var isAuthorReported: (_ author: String) -> Bool
    var isReported: (_ address: String) -> Bool

    static let live = PackVisibility(
        isMuted: { MuteRepository.shared.isBlocked($0) },
        isAuthorReported: { ReportedContent.shared.isHidden(pubkey: $0) },
        isReported: { ReportedContent.shared.isHidden(coordinate: $0) }
    )

    func isHidden(_ address: RecipeAddress) -> Bool {
        isMuted(address.author) || isAuthorReported(address.author) || isReported(address.text)
            || HiddenRecipes.isHidden(coordinate: address.text)
    }

    /// The recipes to count and show. Those left out aren't mentioned anywhere.
    func recipes(in pack: RecipePack) -> [RecipeAddress] { pack.recipes.filter { !isHidden($0) } }
}
