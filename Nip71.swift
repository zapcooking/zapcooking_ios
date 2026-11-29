import Foundation

enum Nip71 {
    static let kindVideoHorizontal = 21
    static let kindVideoVertical = 22

    struct VideoMeta {
        let url: String
        let mimeType: String?
        let dim: String?
        let duration: Int?
        let hash: String?
        /// NIP-92 imeta `alt` slot — the video's accessibility description.
        let alt: String?

        init(url: String, mimeType: String? = nil, dim: String? = nil, duration: Int? = nil, hash: String? = nil, alt: String? = nil) {
            self.url = url
            self.mimeType = mimeType
            self.dim = dim
            self.duration = duration
            self.hash = hash
            self.alt = alt
        }
    }

    static func buildVideoTags(
        title: String?,
        media: [VideoMeta],
        hashtags: [String] = [],
        contentWarning: String? = nil
    ) -> [[String]] {
        var tags: [[String]] = []
        if let title, !title.isEmpty {
            tags.append(["title", title])
        }
        for entry in media {
            var imeta: [String] = ["imeta", "url \(entry.url)"]
            if let m = entry.mimeType { imeta.append("m \(m)") }
            if let d = entry.dim { imeta.append("dim \(d)") }
            if let dur = entry.duration { imeta.append("duration \(dur)") }
            if let h = entry.hash { imeta.append("x \(h)") }
            if let alt = entry.alt?.trimmingCharacters(in: .whitespacesAndNewlines),
               !alt.isEmpty { imeta.append("alt \(alt)") }
            tags.append(imeta)
        }
        for tag in hashtags {
            tags.append(["t", tag])
        }
        if let cw = contentWarning {
            tags.append(["content-warning", cw])
        }
        return tags
    }

    /// Determine the right video kind from dimensions: vertical (kind 22) when
    /// height > width, else horizontal (kind 21).
    static func kindFor(width: Int, height: Int) -> Int {
        return height > width ? kindVideoVertical : kindVideoHorizontal
    }

    // MARK: - Reading NIP-71 events (embeds, addressable video)

    /// Two families: the regular media kinds above (whose imeta flows through
    /// the NIP-92 gallery path), and the addressable variants (34235, 34236)
    /// that Divine publishes — NIP-33 replaceable events keyed by
    /// `kind:author:d`, with an often-empty `content` and `title` as the
    /// display text.
    static let kindAddressableVideo = 34235
    static let kindAddressableShortVideo = 34236

    static let videoKinds: Set<Int> = [
        kindVideoHorizontal, kindVideoVertical, kindAddressableVideo, kindAddressableShortVideo
    ]

    static func isVideoKind(_ kind: Int?) -> Bool {
        guard let kind else { return false }
        return videoKinds.contains(kind)
    }

    /// The addressable variants only — the kinds an `naddr` / `q` coordinate
    /// can name. Regular 21/22 carry no `d` tag and keep the note surfaces.
    static func isAddressableVideoKind(_ kind: Int?) -> Bool {
        kind == kindAddressableVideo || kind == kindAddressableShortVideo
    }

    // MARK: NIP-33 coordinates

    struct Coordinate: Hashable {
        let kind: Int
        let pubkey: String
        let dTag: String

        var value: String { "\(kind):\(pubkey):\(dTag)" }
    }

    /// Parse a NIP-33 coordinate (`"34236:<pubkey>:<d>"`) as carried by `q`
    /// tags (NIP-18 allows a quote to name an addressable event by address)
    /// and `a` tags. Anything that isn't `<int>:<64-hex>:<string>` —
    /// including a plain 64-hex event id — returns nil, so callers can treat
    /// ids and coordinates differently.
    static func parseCoordinate(_ raw: String) -> Coordinate? {
        let parts = raw.split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 3,
              let kind = Int(parts[0]),
              let pub = Hex.decode(parts[1]), pub.count == 32
        else { return nil }
        return Coordinate(kind: kind, pubkey: parts[1], dTag: parts[2])
    }

    /// The event's own coordinate; nil for non-video kinds and for 21/22
    /// posts without a `d` tag.
    static func coordinate(of event: NostrEvent) -> Coordinate? {
        guard isVideoKind(event.kind) else { return nil }
        let d = dTag(of: event)
        guard !d.isEmpty else { return nil }
        return Coordinate(kind: event.kind, pubkey: event.pubkey, dTag: d)
    }

    static func dTag(of event: NostrEvent) -> String {
        event.tags.first(where: { $0.count >= 2 && $0[0] == "d" })?[1] ?? ""
    }

    // MARK: Playback metadata

    struct Variant {
        let url: String
        let mime: String?
        let isHLS: Bool
    }

    struct Metadata {
        let variants: [Variant]
        /// The variant the player should use, with its imeta-derived poster /
        /// blurhash / dimensions — ready for `InlineVideoView`.
        let primary: MediaMeta
        let title: String?
        let alt: String?
        let duration: TimeInterval?
        let publishedAt: Int?
        let hashtags: [String]
        let contentWarning: String?
        let isShort: Bool
    }

    /// Parse a video event's playback metadata. Returns nil for non-video
    /// kinds and for events with no imeta at all — a bare content-URL video
    /// is the NIP-92 path's job, not this.
    static func metadata(of event: NostrEvent) -> Metadata? {
        guard isVideoKind(event.kind) else { return nil }
        let variants = imetaVariants(event.tags)
        guard !variants.isEmpty else { return nil }

        // Preference order from the cross-client plan: mp4 / H.264 first,
        // then other direct video files, then HLS, then no-mime URLs. Stable
        // within a class so the author's imeta order survives, and `fallback`
        // entries trail their own tag's URL.
        let ranked = variants.enumerated().map { ($0.offset, $0.element) }
            .sorted { lhs, rhs in
                let l = variantClass(lhs.1.mime)
                let r = variantClass(rhs.1.mime)
                return l == r ? lhs.0 < rhs.0 : l < r
            }
            .map(\.1)
        guard let first = ranked.first else { return nil }

        let metaMap = ContentParser.parseImetaTags(event.tags)
        let durations = imetaDurations(event.tags)
        let primary = metaMap[first.url] ?? MediaMeta(url: first.url, mime: first.mime)

        // "dim" is WxH; w/h below 1 means portrait — which also marks a
        // regular 21 as a short even when the kind says otherwise.
        let dimIsPortrait: Bool = {
            guard let ratio = ContentParser.parseAspectRatio(primary.dimension) else { return false }
            return ratio > 0 && ratio < 1
        }()

        return Metadata(
            variants: ranked,
            primary: primary,
            title: firstTag(event, "title"),
            alt: firstTag(event, "alt"),
            duration: firstTag(event, "duration").flatMap { Double($0) } ?? durations[first.url],
            publishedAt: firstTag(event, "published_at").flatMap { Int($0) } ?? event.createdAt,
            hashtags: event.tags.filter { $0.count >= 2 && $0[0] == "t" }.map { $0[1] },
            contentWarning: firstTag(event, "content-warning"),
            isShort: event.kind == kindVideoVertical || event.kind == kindAddressableShortVideo || dimIsPortrait
        )
    }

    /// Walk imeta tags in tag order: one variant per imeta URL, plus one per
    /// `fallback` URL inside the same tag.
    private static func imetaVariants(_ tags: [[String]]) -> [Variant] {
        var out: [Variant] = []
        for tag in tags where tag.first == "imeta" {
            var url: String?
            var mime: String?
            var fallbacks: [String] = []
            for entry in tag.dropFirst() {
                if entry.hasPrefix("url ") { url = String(entry.dropFirst(4)) }
                else if entry.hasPrefix("m ") { mime = String(entry.dropFirst(2)) }
                else if entry.hasPrefix("fallback ") { fallbacks.append(String(entry.dropFirst(9))) }
            }
            if let url {
                out.append(Variant(url: url, mime: mime, isHLS: isHLS(mime)))
            }
            for fallback in fallbacks {
                out.append(Variant(url: fallback, mime: mime, isHLS: isHLS(mime)))
            }
        }
        return out
    }

    /// `duration <seconds>` inside an imeta, keyed by that imeta's URL.
    private static func imetaDurations(_ tags: [[String]]) -> [String: TimeInterval] {
        var out: [String: TimeInterval] = [:]
        for tag in tags where tag.first == "imeta" {
            var url: String?
            var duration: TimeInterval?
            for entry in tag.dropFirst() {
                if entry.hasPrefix("url ") { url = String(entry.dropFirst(4)) }
                else if entry.hasPrefix("duration ") { duration = Double(String(entry.dropFirst(9))) }
            }
            if let url, let duration {
                out[url] = duration
            }
        }
        return out
    }

    private static func isHLS(_ mime: String?) -> Bool {
        guard let mime else { return false }
        return mime.caseInsensitiveCompare("application/x-mpegURL") == .orderedSame
            || mime.caseInsensitiveCompare("application/vnd.apple.mpegurl") == .orderedSame
    }

    private static func variantClass(_ mime: String?) -> Int {
        guard let mime else { return 3 }
        if isHLS(mime) { return 2 }
        if mime.hasPrefix("video/mp4") || mime.hasPrefix("video/quicktime") { return 0 }
        if mime.hasPrefix("video/") { return 1 }
        return 3
    }

    private static func firstTag(_ event: NostrEvent, _ name: String) -> String? {
        event.tags.first(where: { $0.count >= 2 && $0[0] == name })?[1]
    }
}
