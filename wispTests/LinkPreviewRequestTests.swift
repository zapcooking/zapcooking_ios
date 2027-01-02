import Foundation
import Testing
@testable import wisp

struct LinkPreviewRequestTests {
    /// Sites look for "bot" to send the preview of the link itself, and for a browser to send a full page.
    @Test func thePageIsAskedForAsABrowserAndAsABot() throws {
        let request = LinkPreviewService.pageRequest(try #require(URL(string: "https://example.com/with/npub1")))
        let agent = try #require(request.value(forHTTPHeaderField: "User-Agent"))
        #expect(agent.hasPrefix("Mozilla/5.0"))
        #expect(agent.contains("Safari/"))
        #expect(agent.contains("ZapCookingBot/"))
        #expect(request.value(forHTTPHeaderField: "Accept")?.contains("text/html") == true)
        #expect(request.timeoutInterval == 6)
    }
}
