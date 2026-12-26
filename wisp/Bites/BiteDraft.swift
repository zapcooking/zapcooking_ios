import Foundation

/// The Bite someone is working on. It's kept in the folder with its shots, so for one account on
/// this phone only, until a relay has it or it's discarded.
nonisolated struct BiteDraft: Codable, Equatable, Sendable {
    struct Recipe: Codable, Equatable, Sendable {
        /// `30023:<author>:<name>`
        var address: String
        var title: String
    }

    /// The video on its server.
    struct Video: Codable, Equatable, Sendable {
        var url: String
        var mime: String
        var size: Int
        var seconds: Double
        var width: Int?
        var height: Int?
        /// Only when the server says it serves this exact file.
        var hash: String?
        var poster: String?
    }

    /// The clip's `d`: made once, so that every retry and change is the same Bite.
    var d = Self.newD()
    var caption = ""
    var recipe: Recipe?
    var video: Video?
    /// The event as last signed, as JSON. A retry sends this one again.
    private var event: String?

    static let longestCaption = 500

    var signed: NostrEvent? {
        get {
            guard let event, let json = try? JSONSerialization.jsonObject(with: Data(event.utf8)) as? [String: Any] else { return nil }
            return NostrEvent(json: json)
        }
        set { event = newValue?.toJSON() }
    }

    var isBlank: Bool { caption.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && recipe == nil && video == nil && event == nil }

    private static func newD() -> String { (0..<16).map { _ in String(format: "%02x", UInt8.random(in: .min ... .max)) }.joined() }

    /// The draft after its Bite was deleted. It can outlive a live Bite when a relay's answer was
    /// lost, and sending it again would bring the Bite back. What was changed since it was signed
    /// becomes a new Bite. Nil when nothing was.
    func afterDeletion(by owner: String) -> BiteDraft? {
        if BiteTemplate.isUpToDate(self, by: owner) { return nil }
        var next = self
        next.d = Self.newD()
        next.signed = nil
        return next
    }

    // MARK: - On the phone

    static let name = "draft.json"
    private static func file(in folder: URL) -> URL { folder.appendingPathComponent(name) }

    static func load(from folder: URL) -> BiteDraft? {
        (try? Data(contentsOf: file(in: folder))).flatMap { try? JSONDecoder().decode(BiteDraft.self, from: $0) }
    }

    static func delete(from folder: URL) { try? FileManager.default.removeItem(at: file(in: folder)) }

    /// Never makes the folder: `BiteShots` does, and it's gone once the account leaves this phone.
    func save(in folder: URL) throws {
        try JSONEncoder().encode(self).write(to: Self.file(in: folder), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }
}

/// The event a Bite is published as, before it's signed. The rules are "Publishing" in the
/// website's `docs/bites-contract.md`.
nonisolated struct BiteTemplate: Equatable, Sendable {
    let createdAt: Int
    let content: String
    let tags: [[String]]

    private static let recipeRelay = "wss://nos.lol"
    /// Zap Cooking's own entry in the list of Nostr apps (NIP-89).
    static let handler = "31990:319ad3e790634dbe86f14db9c2995b26ee3c6228be55f89c4c7fea9acc01d50a:zap-cooking"
    private static let longestTitle = 100

    /// Nil when the video isn't on a server yet. `client`: the cook's setting for naming the app.
    init?(_ draft: BiteDraft, now: Int, client: [String]? = NostrEvent.clientTagIfEnabled()) {
        guard let video = draft.video else { return nil }
        let signed = draft.signed
        let title = Self.title(of: draft)
        let seconds = Self.text(video.seconds)
        // Later than the version it replaces, even if this phone's clock went back.
        createdAt = signed.map { max(now, $0.createdAt + 1) } ?? now
        content = Self.trimmed(draft.caption)

        var file = ["imeta", "url \(video.url)", "m \(video.mime)"]
        if let width = video.width, let height = video.height { file.append("dim \(width)x\(height)") }
        if let hash = video.hash { file.append("x \(hash)") }
        file.append("size \(video.size)")
        if let poster = video.poster { file.append("image \(poster)") }
        file.append("duration \(seconds)")

        var tags = [["d", draft.d]]
        if !title.isEmpty { tags.append(["title", title]) }
        tags.append(["published_at", signed.flatMap { BiteRules.value("published_at", in: $0) } ?? String(now)])
        tags.append(["alt", Self.alt(title)])
        tags.append(["duration", seconds])
        tags.append(file)
        tags.append(["t", "zapcooking"])
        tags.append(["t", "foodstr"])
        if let recipe = draft.recipe { tags.append(["a", recipe.address, Self.recipeRelay]) }
        if let client { tags.append(client + [Self.handler]) }
        self.tags = tags
    }

    /// What apps that can't show a Bite say instead.
    static func alt(_ title: String) -> String { title.isEmpty ? "Cooking video" : "Cooking video: \(title)" }

    /// The caption's first line, or the recipe's name. Cut at a word if it's long.
    static func title(of draft: BiteDraft) -> String {
        let caption = trimmed(draft.caption)
        let text = caption.isEmpty ? trimmed(draft.recipe?.title ?? "") : caption
        let line = trimmed(String(text.prefix { !$0.isNewline }))
        guard line.count > longestTitle else { return line }
        let start = line.prefix(longestTitle + 1)
        guard let space = start.lastIndex(where: \.isWhitespace) else { return String(line.prefix(longestTitle)) }
        return trimmed(String(start[..<space]))
    }

    /// Whether the signed event still says what the draft says.
    static func isUpToDate(_ draft: BiteDraft, by owner: String, client: [String]? = NostrEvent.clientTagIfEnabled()) -> Bool {
        guard let signed = draft.signed, signed.pubkey == owner, signed.kind == BiteRules.kind,
              let now = BiteTemplate(draft, now: signed.createdAt, client: client) else { return false }
        return now.content == signed.content && now.tags == signed.tags
    }

    /// One decimal at most, and none for a whole number.
    private static func text(_ seconds: Double) -> String {
        let tenths = Int((seconds * 10).rounded())
        return tenths % 10 == 0 ? String(tenths / 10) : "\(tenths / 10).\(tenths % 10)"
    }

    private static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}
