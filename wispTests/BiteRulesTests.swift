import CoreGraphics
import Foundation
import Testing
@testable import wisp

/// `bites-rules.json` holds made-up clips and the website's answers for them, so web, Android
/// and iPhone follow the same rules.
@MainActor
struct BiteRulesTests {
    private final class BundleToken {}

    private let shared: [String: Any]
    private let now: Int
    private let hidden: HiddenBites

    init() throws {
        let bundle = Bundle(for: BundleToken.self)
        let url = try #require(
            bundle.url(forResource: "bites-rules", withExtension: "json", subdirectory: "bites")
                ?? bundle.url(forResource: "bites-rules", withExtension: "json")
        )
        shared = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        now = try #require(shared["now"] as? Int)
        let list = try #require(shared["hidden"])
        hidden = try JSONDecoder().decode(HiddenBites.self, from: JSONSerialization.data(withJSONObject: list))
    }

    private func cases(_ name: String) throws -> [[String: Any]] {
        let found = try #require(shared[name] as? [[String: Any]])
        #expect(!found.isEmpty)
        return found
    }

    private func event(_ json: Any?) throws -> NostrEvent {
        let fields = try #require(json as? [String: Any])
        return try #require(NostrEvent(json: fields))
    }

    private func made(_ tags: [[String]], kind: Int = 34236, by author: String = "") -> NostrEvent {
        NostrEvent(id: "", pubkey: author, kind: kind, createdAt: now, tags: tags, content: "", sig: "")
    }

    private let reasons: [String: BiteRules.LeftOut] = [
        "kind": .kind, "no video": .noVideo, "no cooking tag": .noCookingTag, "off topic": .offTopic, "adult": .adult,
        "too many tags": .tooManyTags, "too long": .tooLong, "future": .future, "hidden": .hidden,
    ]

    @Test func theSameClipsQualifyAsOnTheWebsite_forTheSameReasons() throws {
        let clips = try cases("clips")
        #expect(Set(clips.compactMap { $0["why"] as? String }) == Set(reasons.keys))
        for clip in clips {
            let expected = try (clip["why"] as? String).map { try #require(reasons[$0]) }
            #expect(try BiteRules.whyNot(event(clip["event"]), now: now, hidden: hidden) == expected, "\(clip["name"] ?? "")")
        }
    }

    @Test func theSameVideoPlays_withTheSameLength() throws {
        // The website reads no video at all from a kind that can't be a clip.
        for clip in try cases("clips") where clip["why"] as? String != "kind" {
            let video = BiteVideo(try event(clip["event"]))
            #expect(video?.variants.map(\.url) ?? [] == clip["videos"] as? [String], "\(clip["name"] ?? "")")
            #expect(video?.seconds == clip["seconds"] as? Double, "\(clip["name"] ?? "")")
        }
    }

    @Test func theSameCopyOfAClipIsKept() throws {
        for example in try cases("repeats") {
            let events = try #require(example["events"] as? [Any]).map(event)
            for order in [events, events.reversed()] {
                #expect(BiteRules.withoutRepeats(order).map(\.id) == example["kept"] as? [String], "\(example["name"] ?? "")")
            }
        }
    }

    @Test func theSameDeletionsCount() throws {
        for example in try cases("deletions") {
            let deleted = try BiteRules.isDeleted(event(example["event"]), by: event(example["deletion"]))
            #expect(deleted == example["deleted"] as? Bool, "\(example["name"] ?? "")")
        }
    }

    @Test func theTitleShowsUnlessTheCaptionStartsWithIt() throws {
        for example in try cases("titles") {
            let caption = try #require(example["caption"] as? String)
            #expect(BiteRules.titleToShow(example["title"] as? String, caption: caption) == example["shown"] as? String, "\(example)")
        }
    }

    @Test func nothingIsHiddenByAnEmptyList() throws {
        let byList = try cases("clips").filter { $0["why"] as? String == "hidden" }
        #expect(byList.count == 3)
        for clip in byList { #expect(try BiteRules.whyNot(event(clip["event"]), now: now, hidden: .none) == nil) }
    }

    @Test func aClipIsCroppedOnlyWhenThatHides15PercentOrLess() {
        func fills(_ width: Int, _ height: Int, in frame: CGSize = CGSize(width: 402, height: 792)) -> Bool {
            BiteRules.fillsFrame(clip: CGSize(width: width, height: height), frame: frame)
        }
        #expect(fills(1080, 1920))
        for (width, height) in [(720, 1080), (1080, 1440), (720, 720), (1920, 1080)] { #expect(!fills(width, height)) }
        #expect(fills(85, 100, in: CGSize(width: 100, height: 100)))
        #expect(!fills(84, 100, in: CGSize(width: 100, height: 100)))
        #expect(!fills(0, 0), "size not known")
        #expect(!fills(1080, 1920, in: .zero), "frame not known")
    }

    @Test func aLengthFoundOnlyOnLoadingIsHeldToTheSameLimit() {
        #expect(BiteRules.tooLong(600))
        #expect(BiteRules.tooLong(60.5))
        #expect(!BiteRules.tooLong(60.499))
        #expect(!BiteRules.tooLong(0))
        #expect(!BiteRules.tooLong(.nan) && !BiteRules.tooLong(.infinity), "the player doesn't know")
    }

    @Test func aClipNamesOneRecipe_andOtherLinksAreLeftAlone() {
        let author = String(repeating: "a1", count: 32)
        func linked(_ addresses: String...) -> String? { BiteRules.linkedRecipe(made(addresses.map { ["a", $0] }))?.address }
        #expect(linked("30005:\(author):series", "30023:\(author):soup", "30023:\(author):stew") == "30023:\(author):soup")
        #expect(linked("30023:\(author):soup:2") == "30023:\(author):soup:2", "a name can hold a colon")
        for address in ["30005:\(author):series", "30023:\(author):", "30023:someone:soup", "30023:"] { #expect(linked(address) == nil) }
        #expect(linked() == nil)
    }

    @Test func thePictureAndSizeComeWithTheVideoThatPlays() throws {
        func video(_ slots: String...) throws -> BiteVideo { try #require(BiteVideo(made([["imeta"] + slots], kind: 22))) }
        let clip = try video("url https://v.example/a.mp4", "dim 1080x1920", "image https://v.example/a.jpg")
        #expect(clip.size == CGSize(width: 1080, height: 1920))
        #expect(clip.poster == "https://v.example/a.jpg")
        #expect(try video("url https://v.example/a.mp4", "thumb https://v.example/b.jpg").poster == "https://v.example/b.jpg")
        #expect(try video("url https://v.example/a.mp4", "image http://v.example/a.jpg").poster == nil, "an insecure picture")
        for dim in ["tall", "1080", "0x0", "-1x5", "1x2x3"] {
            #expect(try video("url https://v.example/a.mp4", "dim \(dim)").size == .zero, "\(dim)")
        }
    }

    /// Relays hand on whatever was posted.
    @Test func brokenTagsAreSurvived() {
        let odd = made([[], [""], ["t"], ["d"], ["a"], ["e"], ["imeta"], ["imeta", "", " ", "url"], ["duration"], ["title"]])
        #expect(BiteRules.whyNot(odd, now: now, hidden: hidden) == .noVideo)
        #expect(BiteRules.linkedRecipe(odd) == nil)
        #expect(BiteRules.clipKey(odd) == "34236::")
        #expect(!BiteRules.isDeleted(odd, by: made([[], ["a"], ["e"]], kind: 5)))
        #expect(BiteRules.withoutRepeats([odd]).count == 1)
    }
}
