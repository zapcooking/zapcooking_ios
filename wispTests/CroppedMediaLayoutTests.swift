import SwiftUI
import Testing
import UIKit
@testable import wisp

/// A picture that fills its frame must not make the screen around it wider or taller.
/// Hosts the real views, at the width of a phone.
@MainActor
struct CroppedMediaLayoutTests {
    private let width: CGFloat = 390

    private func picture(_ width: CGFloat, _ height: CGFloat) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image {
            UIColor.red.setFill()
            $0.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    /// Puts the picture where the app looks before it downloads one.
    private func cached(_ picture: UIImage, maxPixelSize: CGFloat? = nil) throws -> String {
        let url = "https://example.invalid/\(UUID().uuidString).png"
        DecodedImageCache.storeStatic(picture, for: InlineMediaLoader.staticKey(url: try #require(URL(string: url)), maxPixelSize: maxPixelSize))
        return url
    }

    /// The size the view takes on screen, once it had time to appear.
    private func size(_ view: some View) async throws -> CGSize {
        let host = UIHostingController(rootView: view.environment(AppSettings.shared))
        host.safeAreaRegions = []
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: width, height: 844)
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        return host.sizeThatFits(in: CGSize(width: width, height: 844))
    }

    private func withoutAutoplay<T>(_ body: () async throws -> T) async rethrows -> T {
        let saved = AppSettings.shared.videoAutoplay
        AppSettings.shared.videoAutoplay = false
        defer { AppSettings.shared.videoAutoplay = saved }
        return try await body()
    }

    /// 1080x463 is the photo from the report. 1600x900 is a common one.
    @Test(arguments: [CGSize(width: 1080, height: 463), CGSize(width: 1600, height: 900), CGSize(width: 900, height: 1600)])
    func theCheffySheetStaysAsWideAsTheScreen(photo: CGSize) async throws {
        let url = try cached(picture(photo.width, photo.height), maxPixelSize: 900)
        let note = NostrEvent(id: String(repeating: "1", count: 64), pubkey: String(repeating: "a", count: 64),
                              kind: 1, createdAt: 1, tags: [], content: url, sig: "")
        let keypair = Keypair(privkey: String(repeating: "1", count: 64), pubkey: String(repeating: "2", count: 64))
        let size = try await size(NoteReviewSheet(parent: note, imageUrls: [url], keypair: keypair))
        #expect(size.width <= width, "\(size)")
    }

    /// Before the shape of the video is known its box is 4:5, and the blurred picture is square.
    @Test func aVideoBeforeItPlaysKeepsItsBox() async throws {
        try await withoutAutoplay {
            for (dimension, ratio) in [("800x1000", 4.0 / 5.0), ("1600x900", 16.0 / 9.0)] {
                let meta = MediaMeta(url: "https://example.invalid/a.mp4", dimension: dimension, blurhash: "L75}g#KDxdV]KC-aNDRi$WEGsYoh")
                let size = try await size(InlineVideoView(meta: meta))
                #expect(abs(size.width - width) < 1, "\(dimension): \(size)")
                #expect(abs(size.height - width / ratio) < 1, "\(dimension): \(size)")
            }
        }
    }

    @Test(arguments: [CGSize(width: 1080, height: 463), CGSize(width: 900, height: 1600)])
    func aVideoCardIsNoLargerThanWithoutItsPoster(poster: CGSize) async throws {
        func card(_ image: String?) -> VideoCardContent {
            let imeta = ["imeta", "url https://example.invalid/a.mp4", "m video/mp4", "dim 1600x900"] + (image.map { ["image \($0)"] } ?? [])
            return VideoCardContent(event: NostrEvent(id: String(repeating: "1", count: 64), pubkey: String(repeating: "a", count: 64), kind: 34235,
                                                      createdAt: 1, tags: [["d", "x"], ["title", "Soup"], imeta], content: "", sig: ""), profiles: [:])
        }
        let plain = try await size(card(nil))
        let size = try await size(card(try cached(picture(poster.width, poster.height))))
        #expect(size == plain)
        #expect(size.width <= width)
    }
}
