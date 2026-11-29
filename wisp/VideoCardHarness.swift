#if DEBUG
import SwiftUI

/// Debug-only host for the NIP-71 video surfaces, reached with the
/// `-VideoCardHarness` launch argument (same pattern as
/// `-NotificationRowHarness`). Hosts real `PostCardView` rows without
/// login for the three feed inputs from the cross-client plan:
/// 1. the benchmark quote — kind 1, `#foodstr`, the `nostr:naddr1…` link
///    in content and the video's coordinate in the `q` tag (embed card);
/// 2. the addressable video itself (kind 34236, Divine's "Cheesy Ground
///    Beef Pie" coordinate and media URLs);
/// 3. a kind-6 repost wrapping the quote (`resolveRepost` path).
/// The video event is seeded into `VideoCache` so the cards resolve from
/// memory with no relay round-trip; the poster/player still stream the
/// real mp4 from media.divine.video.
struct VideoCardHarness: View {
    @State private var path = NavigationPath()
    private let keypair: Keypair
    private let quoteEvent: NostrEvent
    private let videoEvent: NostrEvent
    private let repostEvent: NostrEvent
    private let profiles: [String: ProfileData]

    init() {
        let keypair = Self.randomKeypair()
        self.keypair = keypair
        let video = Self.makeVideoEvent()
        let quote = Self.makeQuoteEvent()
        let repost = Self.makeRepostEvent(of: quote)
        self.videoEvent = video
        self.quoteEvent = quote
        self.repostEvent = repost
        let profile = Self.makeAuthorProfile()
        self.profiles = [Self.authorPubkey: profile]
        Self.seedVideoCache(video)
        Self.seedProfile(profile)
    }

    var body: some View {
        NavigationStack(path: $path) {
            ScrollView {
                VStack(spacing: 0) {
                    PostCardView(
                        event: quoteEvent,
                        profile: profiles[quoteEvent.pubkey],
                        profiles: profiles,
                        onProfileTap: { _ in },
                        onNoteTap: { _ in },
                        onHashtagTap: { _ in }
                    )
                    .accessibilityIdentifier("video-harness-quote")
                    Divider().overlay(Color.wispSurfaceVariant.opacity(0.4))
                    PostCardView(
                        event: videoEvent,
                        profile: profiles[videoEvent.pubkey],
                        profiles: profiles,
                        onProfileTap: { _ in },
                        onNoteTap: { _ in },
                        onHashtagTap: { _ in }
                    )
                    .accessibilityIdentifier("video-harness-direct")
                    Divider().overlay(Color.wispSurfaceVariant.opacity(0.4))
                    PostCardView(
                        event: repostEvent,
                        profile: profiles[repostEvent.pubkey],
                        profiles: profiles,
                        onProfileTap: { _ in },
                        onNoteTap: { _ in },
                        onHashtagTap: { _ in }
                    )
                    .accessibilityIdentifier("video-harness-repost")
                }
            }
            .navigationDestination(for: VideoRoute.self) { route in
                VideoView(route: route, keypair: keypair, path: $path)
            }
            .navigationDestination(for: ProfileRoute.self) { _ in EmptyView() }
            .navigationDestination(for: ThreadRoute.self) { _ in EmptyView() }
        }
        .background(Color.wispBackground)
    }

    // MARK: - Fixtures (benchmark event A's coordinate + media)

    static let authorPubkey = "df478568479de26b4a83c1bdc4dbab61b5cc82e1a312e2b28bc815a12a951e67"
    static let videoDTag = "08957a8e6d528a35e10eb52e35dd308cd5875761749a924324dd5587cefc1db6"
    /// The reported naddr, verbatim.
    static let naddrA = "naddr1qpqrqwpex5mkzwr9xejr2v3cvyen2ef3xpjkydfjv5en2eryxvcrscmyx5urwdfhxccnwdpevyunydpnxg6xgep4x5urwcm9ve3nzerzxcq36amnwvaz7tmwdaehgu3wvf5hgcm0d9hx2u3wwdhkx6tpdshsygxlg7zks3uauf454q7phhzdh2mpkhxg9cdrzt3t9z7gzksj49g7vupsgqqqsk7qvj9z96"

    private static func makeVideoEvent() -> NostrEvent {
        NostrEvent(
            id: "harness-video-34236",
            pubkey: authorPubkey,
            kind: Nip71.kindAddressableShortVideo,
            createdAt: 1795972364,
            tags: [
                ["d", videoDTag],
                ["imeta",
                 "url https://media.divine.video/\(videoDTag)",
                 "m video/mp4",
                 "image https://media.divine.video/d2a649a961509cdff4cf807b770f79c452199ba0ce05c0a17cb0bdc37da2fe4e",
                 "blurhash TNG*$k-ONetSM{NH0gIVRjIAtRs+",
                 "dim 1080x1920",
                 "size 7126736"],
                ["title", "Cheesy Ground Beef Pie"],
                ["t", "foodstr"],
                ["published_at", "1795918029"],
                ["duration", "6"],
                ["alt", "Cheesy Ground Beef Pie"],
            ],
            content: "",
            sig: ""
        )
    }

    private static func makeQuoteEvent() -> NostrEvent {
        NostrEvent(
            id: "harness-quote-kind1",
            pubkey: authorPubkey,
            kind: 1,
            createdAt: 1795972482,
            tags: [
                ["t", "foodstr"],
                ["q", "34236:\(authorPubkey):\(videoDTag)", "wss://nostr.bitcoiner.social/", authorPubkey],
            ],
            content: "#foodstr\n\nnostr:\(naddrA)",
            sig: ""
        )
    }

    private static func makeRepostEvent(of quote: NostrEvent) -> NostrEvent {
        NostrEvent(
            id: "harness-repost-kind6",
            pubkey: authorPubkey,
            kind: 6,
            createdAt: 1795972600,
            tags: [["e", quote.id, "", "mention"]],
            content: quote.toJSON(),
            sig: ""
        )
    }

    private static func makeAuthorProfile() -> ProfileData {
        ProfileData(pubkey: authorPubkey, json: ["name": "marc", "display_name": "Marc"])
    }

    private static func seedVideoCache(_ video: NostrEvent) {
        Task { @MainActor in
            VideoCache.shared.store(video)
        }
    }

    private static func seedProfile(_ profile: ProfileData) {
        let event = NostrEvent(
            id: "harness-profile-kind0-video",
            pubkey: authorPubkey,
            kind: 0,
            createdAt: Int(Date().timeIntervalSince1970),
            tags: [],
            content: #"{"name":"marc","display_name":"Marc"}"#,
            sig: ""
        )
        ProfileRepository.shared.updateFromEvent(event)
    }

    private static func randomKeypair() -> Keypair {
        let priv = Schnorr.randomPrivkey()
        let pub = (try? Schnorr.xonlyPubkey(privkey32: priv)) ?? Data(count: 32)
        return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(pub))
    }
}
#endif
