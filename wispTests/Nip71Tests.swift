import Testing
import Foundation
@testable import wisp

struct Nip71Tests {

    // MARK: - Fixture integrity (verbatim guarantees)

    /// The fixtures are byte-accurate: recomputing the NIP-01 id and
    /// verifying the Schnorr signature proves the JSON survived transcription.
    @Test func fixtureA_isVerbatim() {
        let event = Nip71Fixtures.eventA
        #expect(event != nil)
        #expect(event?.id == Nip71Fixtures.eventAId)
        #expect(event?.hasValidSignature() == true)
    }

    @Test func fixtureB_isVerbatim() {
        let event = Nip71Fixtures.eventB
        #expect(event != nil)
        #expect(event?.id == Nip71Fixtures.eventBId)
        #expect(event?.hasValidSignature() == true)
    }

    // MARK: - NIP-19 decode of the reported links

    @Test func naddrADecodesToVideoCoordinate() throws {
        let uri = try #require(Nip19.decodeNostrUri(Nip71Fixtures.naddrA))
        guard case .addressRef(let dTag, let relays, let author, let kind) = uri else {
            Issue.record("expected addressRef, got \(uri)")
            return
        }
        #expect(kind == Nip71.kindAddressableShortVideo)
        #expect(dTag == Nip71Fixtures.dTagA)
        #expect(author == Nip71Fixtures.authorPubkey)
        #expect(relays.contains("wss://nostr.bitcoiner.social/"))
    }

    @Test func neventBDecodesToQuoteEvent() throws {
        let uri = try #require(Nip19.decodeNostrUri(Nip71Fixtures.neventB))
        guard case .noteRef(let eventId, let relays, let author) = uri else {
            Issue.record("expected noteRef, got \(uri)")
            return
        }
        #expect(eventId == Nip71Fixtures.eventBId)
        #expect(author == Nip71Fixtures.authorPubkey)
        #expect(relays.contains("wss://relay.divine.video"))
    }

    // MARK: - Metadata parsing (event A)

    @Test func eventAParsesPlaybackMetadata() throws {
        let event = try #require(Nip71Fixtures.eventA)
        let meta = try #require(Nip71.metadata(of: event))
        #expect(meta.title == "Cheesy Ground Beef Pie")
        #expect(meta.duration == 6)
        #expect(meta.publishedAt == 1795918029)
        #expect(meta.hashtags == ["foodstr"])
        #expect(meta.contentWarning == nil)
        #expect(meta.isShort)  // kind 34236 and dim 1080x1920
        // mp4 on media.divine.video, poster from the imeta `image` entry.
        #expect(meta.primary.url == "https://media.divine.video/\(Nip71Fixtures.dTagA)")
        #expect(meta.primary.mime == "video/mp4")
        #expect(meta.primary.dimension == "1080x1920")
        #expect(meta.primary.posterUrl == "https://media.divine.video/d2a649a961509cdff4cf807b770f79c452199ba0ce05c0a17cb0bdc37da2fe4e")
        #expect(meta.variants.count == 1)
    }

    @Test func nonVideoKindHasNoMetadata() throws {
        let note = try #require(Nip71Fixtures.eventB)
        #expect(Nip71.metadata(of: note) == nil)
    }

    @Test func videoKindWithoutImetaHasNoMetadata() {
        let event = makeVideoEvent(kind: 34236, tags: [["d", "abc"], ["title", "No media"]])
        #expect(Nip71.metadata(of: event) == nil)
    }

    // MARK: - Variant preference

    @Test func mp4VariantWinsOverHLS() throws {
        let event = makeVideoEvent(kind: 34236, tags: [
            ["d", "v"],
            ["imeta", "url https://cdn.example/hls.m3u8", "m application/x-mpegURL", "image https://cdn.example/p.jpg"],
            ["imeta", "url https://cdn.example/direct.mp4", "m video/mp4", "image https://cdn.example/p.jpg"],
            ["title", "Two variants"]
        ])
        let meta = try #require(Nip71.metadata(of: event))
        // Plan rule: mp4 / H.264 preferred, HLS second — regardless of tag order.
        #expect(meta.primary.url == "https://cdn.example/direct.mp4")
        #expect(meta.variants.map(\.url) == ["https://cdn.example/direct.mp4", "https://cdn.example/hls.m3u8"])
        #expect(meta.primary.posterUrl == "https://cdn.example/p.jpg")
    }

    @Test func fallbackURLsBecomeVariants() throws {
        let event = makeVideoEvent(kind: 34236, tags: [
            ["d", "v"],
            ["imeta", "url https://primary.example/v.mp4", "m video/mp4",
             "fallback https://mirror.example/v.mp4"],
            ["title", "Mirrored"]
        ])
        let meta = try #require(Nip71.metadata(of: event))
        #expect(meta.variants.map(\.url) == ["https://primary.example/v.mp4", "https://mirror.example/v.mp4"])
        #expect(meta.primary.url == "https://primary.example/v.mp4")
    }

    // MARK: - Short detection

    @Test func shortKindsAndPortraitDims() {
        let shortKind = makeVideoEvent(kind: 34236, tags: [["d", "v"], ["imeta", "url https://x/v.mp4", "m video/mp4"]])
        #expect(Nip71.metadata(of: shortKind)?.isShort == true)

        // Regular kind 22 is a short even with landscape dim.
        let kind22 = makeVideoEvent(kind: 22, tags: [["imeta", "url https://x/v.mp4", "m video/mp4", "dim 1920x1080"]])
        #expect(Nip71.metadata(of: kind22)?.isShort == true)

        // Regular kind 21 is only a short when the video is portrait.
        let kind21Portrait = makeVideoEvent(kind: 21, tags: [["imeta", "url https://x/v.mp4", "m video/mp4", "dim 1080x1920"]])
        #expect(Nip71.metadata(of: kind21Portrait)?.isShort == true)

        let kind21Landscape = makeVideoEvent(kind: 21, tags: [["imeta", "url https://x/v.mp4", "m video/mp4", "dim 1920x1080"]])
        #expect(Nip71.metadata(of: kind21Landscape)?.isShort == false)
    }

    // MARK: - NIP-33 coordinates in q tags (benchmark 2's defect)

    @Test func qTagCoordinateParses() throws {
        let quote = try #require(Nip71Fixtures.eventB)
        let q = try #require(quote.tags.first(where: { $0.count >= 2 && $0[0] == "q" }))
        let coordinate = try #require(Nip71.parseCoordinate(q[1]))
        #expect(coordinate.kind == Nip71.kindAddressableShortVideo)
        #expect(coordinate.pubkey == Nip71Fixtures.authorPubkey)
        #expect(coordinate.dTag == Nip71Fixtures.dTagA)
        // The quoted note's content links the same coordinate.
        let uri = try #require(Nip19.decodeNostrUri(Nip71Fixtures.naddrA))
        guard case .addressRef(let dTag, _, let author, _) = uri else {
            Issue.record("expected addressRef")
            return
        }
        #expect(dTag == coordinate.dTag && author == coordinate.pubkey)
    }

    @Test func eventIdsAreNotCoordinates() {
        // A 64-hex event id (the common q shape) is not a coordinate.
        #expect(Nip71.parseCoordinate(Nip71Fixtures.eventBId) == nil)
        // Malformed shapes.
        #expect(Nip71.parseCoordinate("34236") == nil)
        #expect(Nip71.parseCoordinate("34236:short:d") == nil)
        #expect(Nip71.parseCoordinate("notakind:\(Nip71Fixtures.authorPubkey):d") == nil)
        #expect(Nip71.parseCoordinate("") == nil)
    }

    // MARK: - Kind classification

    @Test func kindClassification() {
        for kind in [Nip71.kindVideoHorizontal, Nip71.kindVideoVertical, Nip71.kindAddressableVideo, Nip71.kindAddressableShortVideo] {
            #expect(Nip71.isVideoKind(kind))
        }
        #expect(!Nip71.isVideoKind(1))
        #expect(!Nip71.isVideoKind(30023))
        #expect(!Nip71.isVideoKind(nil))

        #expect(Nip71.isAddressableVideoKind(34235))
        #expect(Nip71.isAddressableVideoKind(34236))
        #expect(!Nip71.isAddressableVideoKind(21))
        #expect(!Nip71.isAddressableVideoKind(22))
    }

    // MARK: - Routing

    @Test func videoRouteFromEventInHand() throws {
        let video = try #require(Nip71Fixtures.eventA)
        let route = try #require(VideoRoute(event: video))
        #expect(route.kind == Nip71.kindAddressableShortVideo)
        #expect(route.author == Nip71Fixtures.authorPubkey)
        #expect(route.dTag == Nip71Fixtures.dTagA)

        // The quoting note and d-less regular videos never route to the
        // video reader — they stay on the note / thread surfaces.
        let quote = try #require(Nip71Fixtures.eventB)
        #expect(VideoRoute(event: quote) == nil)

        let kind21NoD = makeVideoEvent(kind: 21, tags: [["imeta", "url https://x/v.mp4", "m video/mp4"]])
        #expect(VideoRoute(event: kind21NoD) == nil)
    }

    // MARK: - Helpers

    private func makeVideoEvent(kind: Int, tags: [[String]]) -> NostrEvent {
        NostrEvent(
            id: "test-\(kind)-\(tags.count)",
            pubkey: Nip71Fixtures.authorPubkey,
            kind: kind,
            createdAt: 1_700_000_000,
            tags: tags,
            content: "",
            sig: ""
        )
    }
}
