import CoreGraphics
import Foundation

/// Which clips belong in Bites, and which copy of a clip counts. The rules for web, Android
/// and iPhone are `docs/bites-contract.md` in zapcooking/frontend; this follows the website's
/// `src/lib/bites/rules.ts`.
nonisolated enum BiteRules {
    /// A plain vertical video. It has no address of its own, only an id.
    static let plainKind = 22
    /// A short video that can be replaced by a newer version. Ours are always this kind.
    static let kind = 34236
    static let clipKinds = [plainKind, kind]

    /// A clip needs one of these. `food`, `foodie` and `chef` alone never qualify.
    static let cookingTags = words("""
        foodstr zapcooking cookstr cooking homecooking homecook recipe recipes baking breadbaking \
        sourdough bbq grilling mealprep fermentation cookingtips cookingvideo
        """)
    private static let cooking = Set(cookingTags)
    private static let offTopicTags = Set(words(
        "comedy funny meme memes memestr goblin ufc sports localsports news newspaper media politics"
    ))
    private static let adultTags = Set(words(
        "nsfw porn gayporn sex nude nudity xxx hentai anal blowjob cum cumshot fellatio pussy tits breasts"
    ))
    /// Short on purpose: "chicken breasts" in a title is fine.
    private static let adultWords = Set(words("nsfw porn xxx hentai blowjob cumshot"))

    private static let maxTags = 15
    private static let maxSeconds = 60.0
    static let maxFutureSeconds = 10 * 60
    /// Crop a clip to fill the screen only if at least this much of the picture still shows.
    private static let minShown = 0.85

    private static func words(_ list: String) -> [String] { list.split(separator: " ").map(String.init) }

    enum LeftOut: Equatable { case kind, noVideo, noCookingTag, offTopic, adult, tooManyTags, tooLong, future, hidden }

    /// Why a clip is left out of Bites, or nil if it belongs. Doesn't check the signature.
    static func whyNot(_ event: NostrEvent, now: Int, hidden: HiddenBites) -> LeftOut? {
        guard clipKinds.contains(event.kind) else { return .kind }
        guard let video = BiteVideo(event) else { return .noVideo }

        let tags = Set(event.tags.filter { $0.first == "t" && $0.count > 1 && !$0[1].isEmpty }.map { trimmed($0[1]).lowercased() })
        if tags.isDisjoint(with: cooking) { return .noCookingTag }
        if !tags.isDisjoint(with: offTopicTags) { return .offTopic }

        let text = "\(value("title", in: event) ?? "") \(event.content)".lowercased().unicodeScalars
            .split { !(97...122).contains($0.value) }.map(String.init)
        if hasWarning(event) || !tags.isDisjoint(with: adultTags) || !adultWords.isDisjoint(with: text) { return .adult }

        if tags.count > maxTags { return .tooManyTags }
        if let seconds = video.seconds, tooLong(seconds) { return .tooLong }
        if event.createdAt > now + maxFutureSeconds { return .future }
        return hidden.has(event) ? .hidden : nil
    }

    /// Also for a clip whose length is only known once it loads. A player that doesn't know
    /// the length reports zero, or something that isn't a number.
    static func tooLong(_ seconds: Double) -> Bool { seconds.isFinite && (seconds + 0.5).rounded(.down) > maxSeconds }

    static func hasWarning(_ event: NostrEvent) -> Bool { event.tags.contains { $0.first == "content-warning" } }

    /// What identifies a clip across versions: its address, or its id for kind 22.
    static func clipKey(_ event: NostrEvent) -> String {
        event.kind == kind ? "\(kind):\(event.pubkey):\(dTag(of: event))" : event.id
    }

    static func dTag(of event: NostrEvent) -> String { value("d", in: event) ?? "" }

    /// The title, unless the caption already starts with it: ours is its first line.
    static func titleToShow(_ title: String?, caption: String) -> String {
        let shown = trimmed(title ?? "")
        return trimmed(caption).hasPrefix(shown) ? "" : shown
    }

    /// Whether to crop the clip to fill the frame, instead of showing all of it with bars.
    static func fillsFrame(clip: CGSize, frame: CGSize) -> Bool {
        guard clip.width > 0, clip.height > 0, frame.width > 0, frame.height > 0 else { return false }
        let ratio = (clip.width / clip.height) / (frame.width / frame.height)
        return min(ratio, 1 / ratio) >= minShown
    }

    /// The recipe a clip links. Other `a` tags (diVine's series) mean something else.
    static func linkedRecipe(_ event: NostrEvent) -> BiteRecipe? {
        guard let address = event.tags.first(where: { $0.first == "a" && $0.count > 1 && $0[1].hasPrefix("30023:") })?[1]
        else { return nil }
        // The name can hold a colon itself.
        let parts = address.split(separator: ":", maxSplits: 2, omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3, isHex64(parts[1].lowercased()), !parts[2].isEmpty else { return nil }
        return BiteRecipe(author: parts[1], dTag: parts[2])
    }

    static func isNewer(_ a: NostrEvent, _ b: NostrEvent) -> Bool {
        a.createdAt == b.createdAt ? a.id < b.id : a.createdAt > b.createdAt
    }

    static func isSameVideo(_ a: NostrEvent, _ b: NostrEvent) -> Bool {
        !Set(sameVideoKeys(a)).isDisjoint(with: sameVideoKeys(b))
    }

    /// One entry per video per creator (a 34236 copy beats a 22), newest first.
    static func withoutRepeats(_ events: [NostrEvent]) -> [NostrEvent] {
        var seen = Set<String>()
        return events.sorted { $0.kind == $1.kind ? isNewer($0, $1) : $0.kind > $1.kind }
            .filter { event in
                let keys = sameVideoKeys(event)
                guard seen.isDisjoint(with: keys) else { return false }
                seen.formUnion(keys)
                return true
            }
            .sorted(by: isNewer)
    }

    /// Whether this deletion request takes this version down.
    static func isDeleted(_ event: NostrEvent, by deletion: NostrEvent) -> Bool {
        guard deletion.kind == 5, deletion.pubkey == event.pubkey else { return false }
        return deletion.tags.contains { tag in
            guard tag.count > 1 else { return false }
            switch tag[0] {
            case "e": return tag[1] == event.id
            case "a": return event.kind == kind && tag[1] == clipKey(event) && deletion.createdAt >= event.createdAt
            default: return false
            }
        }
    }

    /// What marks two events of one creator as the same video: file hash, or URL. A deletion
    /// goes by this, so only the video's own `imeta` counts: a logo or cover shared by two
    /// clips doesn't make them one.
    private static func sameVideoKeys(_ event: NostrEvent) -> [String] {
        let files = event.tags.compactMap(BiteVideo.File.init)
            .map { (hashes: $0.hashes, variants: BiteVideo.playable([$0])) }
            .filter { !$0.variants.isEmpty }
        let videos = files.filter { $0.variants.contains { $0.isHls || $0.mime.hasPrefix("video/") } }
        // None says it's a video: go by the one that plays.
        return (videos.isEmpty ? Array(files.prefix(1)) : videos)
            .flatMap { $0.hashes.filter(isFileHash) + $0.variants.map(\.url) }
            .map { "\(event.pubkey) \($0)" }
    }

    /// Not a blank, a word, one character repeated, or the hash of an empty file.
    private static func isFileHash(_ x: String) -> Bool {
        isHex64(x) && Set(x).count > 1 && !x.hasPrefix("e3b0c44298fc1c149afbf4c8996fb924")
    }

    /// 64 lower-case hex characters.
    static func isHex64(_ text: String) -> Bool {
        text.utf8.count == 64 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func value(_ name: String, in event: NostrEvent) -> String? {
        event.tags.first { $0.first == name }.flatMap { $0.count > 1 ? $0[1] : nil }
    }

    fileprivate static func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
}

/// The recipe a clip links (`30023:<author>:<dTag>`).
nonisolated struct BiteRecipe: Hashable {
    let author: String
    let dTag: String
    var address: String { "30023:\(author):\(dTag)" }
}

/// What a clip's event says about its video.
nonisolated struct BiteVideo: Equatable {
    /// Best first.
    let variants: [Variant]
    let poster: String?
    /// Zero when the event doesn't say.
    let size: CGSize
    let seconds: Double?

    /// `mime` is lower case, and guessed from the address when the event doesn't say.
    struct Variant: Equatable {
        let url: String
        let mime: String
        var isHls: Bool { mime == "application/x-mpegurl" || mime == "application/vnd.apple.mpegurl" }

        fileprivate var rank: Int {
            if isHls { return 2 }
            if mime.hasPrefix("video/mp4") || mime.hasPrefix("video/quicktime") { return 0 }
            return mime.hasPrefix("video/") ? 1 : 3
        }
    }

    /// Nil when there's no `https` address that could be a video.
    init?(_ event: NostrEvent) {
        let files = event.tags.compactMap(File.init)
        variants = Self.playable(files)
        // The length and picture go with the first file, also when it can't be played.
        guard !variants.isEmpty, let main = Self.ranked(files).first?.url else { return nil }
        let file = files.first { $0.url == main }

        let tag = BiteRules.value("duration", in: event).flatMap { BiteRules.trimmed($0).isEmpty ? nil : $0 }
        let said = tag ?? files.last { $0.url == main && Self.positive($0.slots["duration"]) != nil }?.slots["duration"]
        seconds = Self.positive(said)
        poster = (file?.slots["image"] ?? file?.slots["thumb"]).flatMap { Self.isSecure($0) ? $0 : nil }
        size = Self.size(file?.slots["dim"])
    }

    /// One `imeta` tag. Nil without an address.
    struct File {
        let url: String
        /// The last value of each key.
        private(set) var slots: [String: String] = [:]
        private(set) var hashes: [String] = []
        private(set) var fallbacks: [String] = []

        init?(_ tag: [String]) {
            guard tag.first == "imeta" else { return nil }
            for slot in tag.dropFirst() {
                guard let space = slot.firstIndex(of: " ") else { continue }
                let key = slot[..<space].lowercased()
                let value = BiteRules.trimmed(String(slot[slot.index(after: space)...]))
                guard !key.isEmpty, !value.isEmpty else { continue }
                slots[key] = value
                if key == "x" { hashes.append(value.lowercased()) }
                if key == "fallback" { fallbacks.append(value) }
            }
            guard let url = slots["url"] else { return nil }
            self.url = url
        }

        fileprivate var variants: [Variant] {
            let mime = slots["m"]?.lowercased() ?? BiteVideo.guessMime(url)
            return ([url] + fallbacks).map { Variant(url: $0, mime: mime) }
        }
    }

    /// The addresses that could be video, best first.
    static func playable(_ files: [File]) -> [Variant] {
        ranked(files).filter {
            // `image/*` is the guess for an address that says nothing: still worth a try.
            isSecure($0.url) && (!$0.mime.hasPrefix("image/") || $0.mime == unknown)
        }
    }

    /// In the event's own order within a rank.
    private static func ranked(_ files: [File]) -> [Variant] {
        let all = files.flatMap(\.variants)
        return (0...3).flatMap { rank in all.filter { $0.rank == rank } }
    }

    private static func isSecure(_ url: String) -> Bool { url.lowercased().hasPrefix("https://") }

    private static func positive(_ seconds: String?) -> Double? {
        seconds.flatMap { Double(BiteRules.trimmed($0)) }.flatMap { $0.isFinite && $0 > 0 ? $0 : nil }
    }

    /// `1080x1920`
    private static func size(_ dim: String?) -> CGSize {
        let sides = (dim ?? "").lowercased().split(separator: "x", omittingEmptySubsequences: false)
            .map { Int($0.trimmingCharacters(in: .whitespaces)) ?? 0 }
        guard sides.count == 2, sides.allSatisfy({ $0 > 0 }) else { return .zero }
        return CGSize(width: sides[0], height: sides[1])
    }

    private static let unknown = "image/*"

    private static func guessMime(_ url: String) -> String {
        let address = url.prefix { $0 != "#" && $0 != "?" }
        guard let scheme = address.range(of: "://"), let slash = address[scheme.upperBound...].firstIndex(of: "/"),
              let dot = address[slash...].lastIndex(of: ".") else { return unknown }
        switch address[address.index(after: dot)...].lowercased() {
        case "jpg", "jpeg": return "image/jpeg"
        case "png": return "image/png"
        case "gif": return "image/gif"
        case "webp": return "image/webp"
        case "avif": return "image/avif"
        case "svg": return "image/svg+xml"
        case "bmp": return "image/bmp"
        case "mp4", "m4v": return "video/mp4"
        case "webm": return "video/webm"
        case "mov": return "video/quicktime"
        case "mkv": return "video/x-matroska"
        case "avi": return "video/*"
        default: return unknown
        }
    }
}
