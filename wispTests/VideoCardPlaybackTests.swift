import Testing
@testable import wisp

@MainActor
struct VideoCardPlaybackTests {
    private func video(_ kind: Int, _ tags: [[String]] = []) -> NostrEvent {
        NostrEvent(id: "1", pubkey: String(repeating: "a", count: 64), kind: kind, createdAt: 1,
                   tags: tags + [["imeta", "url https://example.com/a.mp4", "m video/mp4"]], content: "", sig: "")
    }

    @Test func aVideoWithoutAPagePlaysInItsCard() {
        #expect(VideoCardContent.playsInPlace(video(21)) && VideoCardContent.playsInPlace(video(22)))
    }

    @Test func aVideoWithAPageOpensIt() {
        for kind in [34235, 34236] {
            #expect(!VideoCardContent.playsInPlace(video(kind, [["d", "x"]])))
        }
        #expect(!VideoCardContent.playsInPlace(video(1)))
    }
}
