import Foundation
import Testing
@testable import wisp

/// Posting a Bite ends with exactly one post, whatever goes wrong. Against made-up relays.
@MainActor
struct BitePostTests {
    private nonisolated static let start = 1_800_000_000
    private static func account(_ byte: UInt8) -> Keypair {
        let key = Data(repeating: byte, count: 32)
        return Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(try! Schnorr.xonlyPubkey(privkey32: key)))
    }
    private let me = Self.account(7)
    private nonisolated static let video = BiteDraft.Video(url: "https://v.example/a.mp4", mime: "video/mp4", size: 900, seconds: 12.34)

    /// The relays act as one, and keep the newest version of each clip.
    private nonisolated final class Relays: @unchecked Sendable {
        enum Way { case take, unreachable, takeWithoutSaying, tooOld }
        private let lock = NSLock()
        private var way = Way.take
        private var clock = BitePostTests.start
        private var looksUp = true
        private var held: [String: NostrEvent] = [:]
        private var events: [NostrEvent] = []

        func set(_ way: Way, clock: Int? = nil, looksUp: Bool = true) {
            lock.withLock { (self.way, self.clock, self.looksUp) = (way, clock ?? self.clock, looksUp) }
        }
        var posts: [NostrEvent] { lock.withLock { Array(held.values) } }
        /// One per try, though each goes to three relays.
        var sent: [NostrEvent] { lock.withLock { events } }
        var now: Int { lock.withLock { clock } }

        func send(_ event: NostrEvent, _ url: String) -> BitePost.Answer {
            lock.withLock {
                if url == BiteDeletion.confirm[0] { events.append(event) }
                if way == .unreachable { return .silent }
                if way == .tooOld, event.createdAt < clock - 60 { return .refused("invalid: created_at too far off") }
                let key = BiteRules.clipKey(event)
                if event.createdAt > held[key]?.createdAt ?? 0 { held[key] = event }
                return way == .takeWithoutSaying ? .silent : .took
            }
        }

        func ask(_ filters: [NostrFilter]) -> BiteAnswer {
            lock.withLock {
                let ids = filters.compactMap(\.ids).flatMap { $0 }
                return BiteAnswer(events: looksUp ? held.values.filter { ids.contains($0.id) } : [], finished: looksUp)
            }
        }
    }

    private final class Phone {
        var account: String?
        var uploads = 0, signs = 0
        var upload: () async throws -> BiteDraft.Video = { BitePostTests.video }
        var refuses = false
        var whileSigning: () -> Void = {}
        var draft: BiteDraft?
        var publishing = 0
    }

    private let relays = Relays()
    private let phone = Phone()

    init() { phone.account = me.pubkey }

    private func fresh(_ caption: String = " Plum cake \nYum") -> BiteDraft {
        var draft = BiteDraft()
        draft.caption = caption
        return draft
    }

    private func post(poster: @escaping () async -> String? = { nil }) -> BitePost {
        let (relays, phone, me) = (relays, phone, me)
        return BitePost(
            owner: me.pubkey,
            upload: { phone.uploads += 1; return try await phone.upload() },
            poster: poster,
            sign: {
                phone.signs += 1
                phone.whileSigning()
                if phone.refuses { throw CancellationError() }
                return try await Signer.sign(keypair: me, kind: BiteRules.kind, tags: $0.tags, content: $0.content, createdAt: $0.createdAt)
            },
            save: { phone.draft = $0 },
            onPublishing: { phone.publishing += 1 },
            send: { relays.send($0, $1) },
            ask: { _, filters, _ in relays.ask(filters) },
            account: { phone.account },
            now: { relays.now }
        )
    }

    private func name(_ outcome: BitePost.Outcome) -> String {
        switch outcome {
        case .live(_, let everywhere): everywhere ? "live" : "live, not everywhere"
        case .notUploaded(let problem): "not uploaded" + (problem.map { ", \($0)" } ?? "")
        case .notSigned: "not signed"
        case .notPublished: "not published"
        case .stopped: "stopped"
        }
    }

    private func saved() throws -> BiteDraft { try #require(phone.draft) }

    // MARK: - One post

    @Test func whenAllGoesWell() async {
        #expect(name(await post().post(fresh())) == "live")
        #expect(relays.posts.count == 1)
        #expect([phone.uploads, phone.signs, phone.publishing] as [Int] == [1, 1, 1])
        #expect(relays.posts.first?.hasValidSignature() == true)
    }

    @Test func whenTheUploadFails_thenWorks() async {
        let draft = fresh()
        phone.upload = { throw URLError(.notConnectedToInternet) }
        #expect(name(await post().post(draft)) == "not uploaded")
        #expect(phone.signs == 0 && relays.sent.isEmpty && phone.draft == nil)
        phone.upload = { throw BiteUpload.Problem.location }
        #expect(name(await post().post(draft)) == "not uploaded, location")
        phone.upload = { Self.video }
        #expect(name(await post().post(draft)) == "live")
        #expect(relays.posts.count == 1)
    }

    @Test func whenPublishingFails_withoutUploadingOrSigningAgain() async throws {
        relays.set(.unreachable)
        #expect(name(await post().post(fresh())) == "not published")
        #expect(try saved().video == Self.video)
        relays.set(.take, clock: Self.start + 3600)
        #expect(name(await post().post(try saved())) == "live")
        #expect([phone.uploads, phone.signs, relays.posts.count] as [Int] == [1, 1, 1])
        #expect(relays.sent.count == 2 && relays.sent[0].id == relays.sent[1].id)
    }

    @Test func whenARelayTakesIt_butTheAnswerIsLost() async throws {
        relays.set(.takeWithoutSaying)
        #expect(name(await post().post(fresh())) == "live")
        #expect(relays.posts.count == 1)
    }

    @Test func whenEvenLookingForItFails_andItIsSentAgain() async throws {
        relays.set(.takeWithoutSaying, looksUp: false)
        #expect(name(await post().post(fresh())) == "not published")
        relays.set(.takeWithoutSaying)
        #expect(name(await post().post(try saved())) == "live")
        #expect(relays.posts.count == 1 && phone.signs == 1)
    }

    @Test func whenItIsChangedAfterALostAnswer_evenIfTheClockWentBack() async throws {
        relays.set(.takeWithoutSaying, looksUp: false)
        _ = await post().post(fresh())
        relays.set(.take, clock: Self.start - 100)
        var changed = try saved()
        changed.caption = "Plum tart"
        #expect(name(await post().post(changed)) == "live")
        let live = try #require(relays.posts.first)
        #expect(relays.posts.count == 1 && phone.uploads == 1)
        #expect(BiteRules.value("title", in: live) == "Plum tart")
        #expect(live.createdAt == Self.start + 1)
        #expect(BiteRules.value("published_at", in: live) == String(Self.start))
    }

    @Test func whenRelaysSayTheSavedEventIsTooOld() async throws {
        relays.set(.unreachable)
        _ = await post().post(fresh())
        relays.set(.tooOld, clock: Self.start + 7200)
        #expect(name(await post().post(try saved())) == "live")
        #expect([phone.uploads, phone.signs, relays.posts.count] as [Int] == [1, 2, 1])
        #expect(BiteRules.value("published_at", in: try #require(relays.posts.first)) == String(Self.start))
    }

    @Test func aRefusalForAnotherReasonIsNotSignedAgain() {
        #expect(BitePost.isTooOld(.refused("invalid: event too old")))
        #expect(!BitePost.isTooOld(.refused("blocked: not on the list")))
        #expect(!BitePost.isTooOld(.silent) && !BitePost.isTooOld(.took))
    }

    // MARK: - Stopping

    @Test func nothingIsSentOnceSomeoneElseIsSignedIn() async throws {
        phone.whileSigning = { phone.account = "someone" }
        #expect(name(await post().post(fresh())) == "stopped")
        #expect(relays.sent.isEmpty)

        phone.account = me.pubkey
        phone.upload = { phone.account = "someone"; return Self.video }
        #expect(name(await post().post(fresh())) == "stopped")
        #expect(phone.signs == 1)
        #expect(try saved().video == Self.video)
        #expect(name(await post().post(fresh())) == "stopped")
        #expect(phone.uploads == 2)
    }

    @Test func aRefusedSignatureKeepsTheUpload() async throws {
        phone.refuses = true
        #expect(name(await post().post(fresh())) == "not signed")
        #expect(relays.sent.isEmpty)
        phone.refuses = false
        #expect(name(await post().post(try saved())) == "live")
        #expect(phone.uploads == 1)
    }

    @Test func anEventSignedForAnotherAccountIsSignedAgain() async throws {
        relays.set(.unreachable)
        _ = await post().post(fresh())
        var draft = try saved()
        let theirs = Self.account(8)
        let template = try #require(BiteTemplate(draft, now: Self.start))
        draft.signed = try await Signer.sign(keypair: theirs, kind: BiteRules.kind, tags: template.tags, content: template.content, createdAt: Self.start)
        relays.set(.take)
        _ = await post().post(draft)
        #expect(relays.posts.map(\.pubkey) == [me.pubkey])
    }

    @Test func withItsPoster_orWithoutOne() async throws {
        _ = await post(poster: { "https://v.example/a.jpg" }).post(fresh())
        #expect(BiteVideo(try #require(relays.sent.last))?.poster == "https://v.example/a.jpg")
        _ = await post().post(fresh())
        #expect(BiteVideo(try #require(relays.sent.last))?.poster == nil)
    }
}

/// The draft on the phone, and the event it becomes.
@MainActor
struct BiteDraftTests {
    private static let start = 1_800_000_000
    private static let client = ["client", "Zap Cooking"]
    private let me = String(repeating: "a", count: 64)
    private let folder = URL.temporaryDirectory.appendingPathComponent("bite-draft-\(UUID().uuidString)")

    private var draft: BiteDraft {
        var draft = BiteDraft()
        draft.caption = " Plum cake \nYum "
        draft.recipe = .init(address: "30023:\(me):plum-cake", title: "Plum Cake")
        draft.video = .init(url: "https://v.example/a.mp4", mime: "video/mp4", size: 900, seconds: 12.34, width: 720, height: 1280)
        return draft
    }

    private func event(_ template: BiteTemplate) -> NostrEvent {
        NostrEvent(id: "x", pubkey: me, kind: BiteRules.kind, createdAt: template.createdAt, tags: template.tags, content: template.content, sig: "x")
    }

    @Test func theEventFollowsTheContract() throws {
        let draft = draft
        let made = try #require(BiteTemplate(draft, now: Self.start, client: Self.client))
        #expect(made.createdAt == Self.start)
        #expect(made.content == "Plum cake \nYum")
        #expect(made.tags == [
            ["d", draft.d], ["title", "Plum cake"], ["published_at", String(Self.start)], ["alt", "Cooking video: Plum cake"], ["duration", "12.3"],
            ["imeta", "url https://v.example/a.mp4", "m video/mp4", "dim 720x1280", "size 900", "duration 12.3"],
            ["t", "zapcooking"], ["t", "foodstr"], ["a", "30023:\(me):plum-cake", "wss://nos.lol"], Self.client + [BiteTemplate.handler],
        ])
        #expect(draft.d.count == 32 && draft.d != BiteDraft().d)
        #expect(BiteRules.whyNot(event(made), now: Self.start, hidden: .none) == nil)
        #expect(BiteRules.linkedRecipe(event(made))?.address == "30023:\(me):plum-cake")
        #expect(BiteTemplate(BiteDraft(), now: Self.start) == nil)
    }

    @Test func theCooksSettingForNamingTheAppCounts() throws {
        #expect(try #require(BiteTemplate(draft, now: 1, client: nil)).tags.allSatisfy { $0.first != "client" })
    }

    @Test func itIsNamedAfterTheCaption_thenTheRecipe_thenNothing() throws {
        func named(_ caption: String, _ recipe: String?) throws -> [String] {
            var draft = draft
            draft.caption = caption
            draft.recipe = recipe.map { .init(address: "x", title: $0) }
            return try #require(BiteTemplate(draft, now: 1)).tags.filter { ["title", "alt"].contains($0[0]) }.map { $0[1] }
        }
        #expect(try named("Best toast\r\nButter it", "Toast") == ["Best toast", "Cooking video: Best toast"])
        #expect(try named("  ", " Plum Cake ") == ["Plum Cake", "Cooking video: Plum Cake"])
        #expect(try named("", nil) == ["Cooking video"])
    }

    @Test func aLongTitleIsCutAtAWord_andNotShownTwice() {
        func title(_ caption: String) -> String {
            var draft = BiteDraft()
            draft.caption = caption
            return BiteTemplate.title(of: draft)
        }
        let words = String(repeating: "word ", count: 19)
        #expect(title(words + "12345") == words + "12345")
        #expect(title(words + "12345 more") == words + "12345")
        #expect(title(words + "123456") == words.trimmingCharacters(in: .whitespaces))
        #expect(title(String(repeating: "👩‍🍳", count: 120)).count == 100)
        for caption in ["Plum cake\nYum", words + "and more", String(repeating: "👩‍🍳", count: 120)] {
            #expect(BiteRules.titleToShow(title(caption), caption: caption) == "")
        }
    }

    @Test func aHashtagInTheCaptionStaysText() throws {
        var draft = draft
        draft.caption = "#nsfw #cake"
        #expect(try #require(BiteTemplate(draft, now: 1)).tags.filter { $0[0] == "t" }.count == 2)
    }

    @Test func itKnowsWhenTheSignedOneIsOutOfDate() throws {
        var signed = draft
        signed.signed = event(try #require(BiteTemplate(signed, now: Self.start)))
        func isUpToDate(_ change: (inout BiteDraft) -> Void) -> Bool {
            var draft = signed
            change(&draft)
            return BiteTemplate.isUpToDate(draft, by: me)
        }
        #expect(isUpToDate { _ in })
        #expect(isUpToDate { $0.caption = "Plum cake \nYum  " })
        #expect(!isUpToDate { $0.caption = "Tart" })
        #expect(!isUpToDate { $0.caption = "" })
        #expect(!isUpToDate { $0.recipe = nil })
        #expect(!isUpToDate { $0.video?.url = "https://v.example/b.mp4" })
        #expect(!isUpToDate { $0.signed = nil })
        #expect(!BiteTemplate.isUpToDate(signed, by: "someone"))
    }

    @Test func itIsThereNextTime_withItsSignedEvent() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        var saved = draft
        saved.caption = "Quotes \" and\nlines, 🍞"
        saved.signed = event(try #require(BiteTemplate(saved, now: Self.start)))
        #expect(throws: (any Error).self) { try saved.save(in: folder) }
        #expect(!FileManager.default.fileExists(atPath: folder.path))

        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(!BiteShots.isWaiting(in: folder) && BiteDraft.load(from: folder) == nil)
        try saved.save(in: folder)
        #expect(BiteShots.isWaiting(in: folder))
        let again = try #require(BiteDraft.load(from: folder))
        #expect(again == saved && BiteTemplate.isUpToDate(again, by: me))

        try Data("half".utf8).write(to: folder.appendingPathComponent(BiteDraft.name))
        #expect(BiteDraft.load(from: folder) == nil)
        try BiteShots.empty(folder)
        #expect(!BiteShots.isWaiting(in: folder))
    }
}
