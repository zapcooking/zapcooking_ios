import Foundation
import Testing
@testable import wisp

/// One Bite being posted while its cook does something else.
@MainActor
struct BitePostingTests {
    private static func account(_ byte: UInt8) -> Keypair {
        let key = Data(repeating: byte, count: 32)
        return Keypair(privkey: Hex.encode(key), pubkey: Hex.encode(try! Schnorr.xonlyPubkey(privkey32: key)))
    }
    private let me = Self.account(7)
    private nonisolated static let video = BiteDraft.Video(url: "https://v.example/a.mp4", mime: "video/mp4", size: 900, seconds: 12)
    private let root = URL.temporaryDirectory.appendingPathComponent("bite-posting-\(UUID().uuidString)")
    private var folder: URL { root.appendingPathComponent(me.pubkey) }

    /// The phone and the relays. Uploading and publishing wait until they're let go.
    private nonisolated final class World: @unchecked Sendable {
        private let lock = NSLock()
        private var state = (uploads: 0, sent: [NostrEvent](), takes: true, holdsUpload: false, holdsSending: false, account: "",
                             holdsStill: false, holdsSigning: false, finds: false, waiting: "")
        var uploads: Int { lock.withLock { state.uploads } }
        /// One per try, though each goes to three relays.
        var sent: [NostrEvent] { lock.withLock { state.sent } }
        var account: String {
            get { lock.withLock { state.account } }
            set { lock.withLock { state.account = newValue } }
        }
        /// `finds`: the relays have what was sent, whatever they said.
        func set(takes: Bool = true, holdsUpload: Bool = false, holdsStill: Bool = false, holdsSigning: Bool = false,
                 holdsSending: Bool = false, finds: Bool = false) {
            lock.withLock {
                (state.takes, state.holdsUpload, state.holdsSending) = (takes, holdsUpload, holdsSending)
                (state.holdsStill, state.holdsSigning, state.finds) = (holdsStill, holdsSigning, finds)
            }
        }
        /// What it got to last.
        var waiting: String { lock.withLock { state.waiting } }
        private func reach(_ step: String) { lock.withLock { state.waiting = step } }

        /// These two go on when they're cancelled, as a signer app may.
        func still() async -> String? {
            reach("still")
            while lock.withLock({ state.holdsStill }) { await Self.moment() }
            return nil
        }
        func signing() async {
            reach("signing")
            while lock.withLock({ state.holdsSigning }) { await Self.moment() }
        }
        private static func moment() async { await Task.detached { try? await Task.sleep(for: .milliseconds(5)) }.value }

        func ask() -> BiteAnswer { lock.withLock { BiteAnswer(events: state.finds ? state.sent : [], finished: true) } }

        private func wait(_ holds: () -> Bool) async throws { while holds() { try await Task.sleep(for: .milliseconds(5)) } }

        func upload() async throws -> BiteDraft.Video {
            lock.withLock { state.uploads += 1 }
            reach("upload")
            try await wait { lock.withLock { state.holdsUpload } }
            // Stopped is stopped, even if the test let go of it right after.
            try Task.checkCancellation()
            return BitePostingTests.video
        }
        func send(_ event: NostrEvent, _ url: String) async -> BitePost.Answer {
            if url == BiteDeletion.confirm[0] { lock.withLock { state.sent.append(event) } }
            reach("sending")
            try? await wait { lock.withLock { state.holdsSending } }
            return lock.withLock { state.takes } ? .took : .silent
        }
    }

    /// The time the phone gives in the background.
    private final class Clock {
        var ranOut: () -> Void = {}
        var ended = 0
    }

    private let world = World()
    private let clock = Clock()

    init() throws {
        world.account = me.pubkey
        try FileManager.default.createDirectory(at: root.appendingPathComponent(me.pubkey), withIntermediateDirectories: true)
        try Data("shot".utf8).write(to: root.appendingPathComponent(me.pubkey).appendingPathComponent("1.mov"))
    }

    private func posting() -> BitePosting {
        let (world, root, clock) = (world, root, clock)
        return BitePosting(make: { keypair, _, onProgress in
            BitePost(
                owner: keypair.pubkey,
                upload: {
                    onProgress(0.4)
                    return try await world.upload()
                },
                poster: { await world.still() },
                sign: {
                    await world.signing()
                    return try await Signer.sign(keypair: keypair, kind: BiteRules.kind, tags: $0.tags, content: $0.content, createdAt: $0.createdAt)
                },
                send: { await world.send($0, $1) },
                ask: { _, _, _ in world.ask() },
                account: { world.account },
                now: { 1_800_000_000 }
            )
        }, folder: { root.appendingPathComponent($0) }, time: { ranOut in
            clock.ranOut = ranOut
            return { clock.ended += 1 }
        })
    }

    private func name(_ phase: BitePosting.Phase) -> String {
        switch phase {
        case .idle: "idle"
        case .uploading(let part): "uploading \(Int((part * 100).rounded()))"
        case .publishing: "publishing"
        case .live(_, let everywhere): everywhere ? "live" : "live, not everywhere"
        case .failed(let why): "failed: \(why)"
        }
    }

    private func reaches(_ phase: String, _ posting: BitePosting) async -> Bool {
        for _ in 0..<400 {
            if name(posting.phase) == phase { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("\(name(posting.phase)), not \(phase)")
        return false
    }

    private func draft(_ caption: String = "Soup") -> BiteDraft {
        var draft = BiteDraft()
        draft.caption = caption
        return draft
    }

    private func files() -> [String] { ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted() }

    private func deletion(of d: String) -> NostrEvent {
        NostrEvent(id: "gone", pubkey: me.pubkey, kind: 5, createdAt: 1, tags: [["a", "34236:\(me.pubkey):\(d)"]], content: "", sig: "")
    }

    @Test func itSaysWhereItIs_andNothingIsLeftOnThePhoneOnceItIsLive() async {
        defer { try? FileManager.default.removeItem(at: root) }
        world.set(holdsUpload: true, holdsSending: true)
        let posting = posting()
        #expect(posting.start(draft(), file: nil, by: me))
        #expect(await reaches("uploading 40", posting))
        #expect(files() == ["1.mov", "draft.json"])
        // Two taps on Post, or another Bite.
        #expect(!posting.start(draft(), file: nil, by: me))
        posting.release()
        #expect(posting.isBusy)

        world.set(holdsSending: true)
        #expect(await reaches("publishing", posting))
        posting.cancel()
        #expect(posting.isBusy)
        world.set()
        #expect(await reaches("live", posting))
        #expect(world.uploads == 1 && world.sent.count == 1)
        #expect(files().isEmpty)
        posting.release()
        #expect(name(posting.phase) == "idle")
    }

    @Test func afterAFailure_itWaitsForATap_andGoesOnFromThere() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        world.set(takes: false)
        let posting = posting()
        posting.start(draft(), file: nil, by: me)
        #expect(await reaches("failed: publishing", posting))
        #expect(BiteDraft.load(from: folder)?.video == Self.video)
        #expect(files() == ["1.mov", "draft.json"])
        #expect(world.sent.count == 1)

        world.set()
        posting.tryAgain()
        #expect(await reaches("live", posting))
        #expect(world.uploads == 1)
        #expect(world.sent.count == 2 && world.sent[0].id == world.sent[1].id)
        posting.tryAgain()
        #expect(name(posting.phase) == "live")
    }

    @Test func cancelledDuringTheUpload_theDraftStays() async {
        defer { try? FileManager.default.removeItem(at: root) }
        world.set(holdsUpload: true)
        let posting = posting()
        let draft = draft()
        posting.start(draft, file: nil, by: me)
        #expect(await reaches("uploading 40", posting))
        posting.cancel()
        #expect(name(posting.phase) == "idle")
        #expect(BiteDraft.load(from: folder) == draft)

        world.set()
        #expect(posting.start(draft, file: nil, by: me))
        #expect(await reaches("live", posting))
        #expect(world.sent.count == 1)
    }

    @Test func anotherAccountNeitherSendsNorSeesIt() async {
        defer { try? FileManager.default.removeItem(at: root) }
        world.set(holdsUpload: true)
        let posting = posting()
        posting.start(draft(), file: nil, by: me)
        #expect(await reaches("uploading 40", posting))
        posting.accountChanged(to: me.pubkey)
        #expect(posting.isBusy)
        world.account = "someone"
        posting.accountChanged(to: "someone")
        #expect(name(posting.phase) == "idle")
        world.set()
        try? await Task.sleep(for: .milliseconds(100))
        #expect(world.sent.isEmpty && name(posting.phase) == "idle")
        #expect(files() == ["1.mov", "draft.json"])

        world.account = me.pubkey
        posting.start(draft(), file: nil, by: me)
        #expect(await reaches("live", posting))
        posting.accountChanged(to: nil)
        #expect(name(posting.phase) == "idle")
    }

    @Test func everyFailureIsSaid_andOnlyTriedAgainWhenThatCanHelp() {
        let failures: [(BitePosting.Failure, Bool)] = [
            (.upload(nil), true), (.upload(.notTaken), true), (.publishing, true), (.signing, true),
            (.upload(.missing), false), (.upload(.length), false), (.upload(.location), false),
        ]
        for (failure, again) in failures {
            #expect(failure.canTryAgain == again)
            #expect(BitesText.text(.failed(failure))?.contains("Try again.") == again)
        }
        #expect(Set(failures.compactMap { BitesText.text(.failed($0.0)) }).count == failures.count)
        #expect(BitesText.text(.idle) == nil)
        #expect(BitesText.text(.uploading(0.999)) == "Posting your Bite... 99%")
    }

    @Test func oneThatWasLiveAllAlongIsShown_butNotOverOneThatIsPosting() async {
        defer { try? FileManager.default.removeItem(at: root) }
        let event = NostrEvent(id: "x", pubkey: me.pubkey, kind: BiteRules.kind, createdAt: 1, tags: [["d", "soup"]], content: "", sig: "")
        let posting = posting()
        posting.showLive(event, everywhere: false)
        #expect(name(posting.phase) == "live, not everywhere")
        world.set(holdsUpload: true)
        posting.start(draft(), file: nil, by: me)
        posting.showLive(event, everywhere: true)
        #expect(posting.isBusy)
        posting.cancel()
    }

    // MARK: - The phone pauses the app

    private func reaches(_ step: String) async -> Bool {
        for _ in 0..<400 {
            if world.waiting == step { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// Whatever it was doing, coming back never posts it. It waits for a tap.
    @Test(arguments: ["upload", "still", "signing"])
    func whenTheTimeRunsOutBeforeItIsSent_nothingIsSentLater(step: String) async {
        defer { try? FileManager.default.removeItem(at: root) }
        world.set(holdsUpload: step == "upload", holdsStill: step == "still", holdsSigning: step == "signing")
        let posting = posting()
        posting.start(draft(), file: nil, by: me)
        #expect(await reaches(step))
        clock.ranOut()
        // Back in the app, where all of it would work now.
        world.set()
        #expect(await reaches(step == "upload" ? "failed: upload(nil)" : "failed: publishing", posting))
        try? await Task.sleep(for: .milliseconds(100))
        #expect(world.sent.isEmpty && clock.ended == 1)
        #expect(files() == ["1.mov", "draft.json"])

        posting.tryAgain()
        #expect(await reaches("live", posting))
        #expect(world.sent.count == 1 && world.uploads == (step == "upload" ? 2 : 1))
    }

    @Test func whenTheTimeRunsOutAfterItIsSent_oneThatARelayHasIsStillLive() async {
        defer { try? FileManager.default.removeItem(at: root) }
        world.set(takes: false, holdsSending: true, finds: true)
        let posting = posting()
        posting.start(draft(), file: nil, by: me)
        #expect(await reaches("sending"))
        clock.ranOut()
        #expect(await reaches("live", posting))
        #expect(world.sent.count == 1 && files().isEmpty)
    }

    @Test func whenTheTimeRunsOutAfterItIsSent_andNoRelayHasIt_itWaitsForATap() async {
        defer { try? FileManager.default.removeItem(at: root) }
        world.set(takes: false, holdsSending: true)
        let posting = posting()
        posting.start(draft(), file: nil, by: me)
        #expect(await reaches("sending"))
        clock.ranOut()
        #expect(await reaches("failed: publishing", posting))
        #expect(world.sent.count == 1 && files() == ["1.mov", "draft.json"])
    }

    // MARK: - Deleted

    @Test func aDeletedBiteIsNotCalledLive() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        let posting = posting()
        let draft = draft()
        posting.start(draft, file: nil, by: me)
        #expect(await reaches("live", posting))
        posting.deleted(deletion(of: "another"))
        #expect(name(posting.phase) == "live")
        posting.deleted(deletion(of: draft.d))
        #expect(name(posting.phase) == "idle")
    }

    /// The answer was lost, so the Bite was up while its draft waited here.
    @Test func theDraftOfADeletedBiteCannotBringItBack() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        world.set(takes: false)
        let posting = posting()
        let draft = draft()
        posting.start(draft, file: nil, by: me)
        #expect(await reaches("failed: publishing", posting))
        posting.deleted(deletion(of: "another"))
        #expect(name(posting.phase) == "failed: publishing")
        posting.deleted(deletion(of: draft.d))
        #expect(name(posting.phase) == "idle")
        #expect(files().isEmpty)
        world.set()
        posting.tryAgain()
        #expect(name(posting.phase) == "idle" && world.sent.count == 1)
    }

    @Test func whatWasChangedSinceBecomesANewBite() async throws {
        defer { try? FileManager.default.removeItem(at: root) }
        world.set(takes: false)
        let first = posting()
        first.start(draft(), file: nil, by: me)
        #expect(await reaches("failed: publishing", first))
        var changed = try #require(BiteDraft.load(from: folder))
        changed.caption = "Stew"
        try changed.save(in: folder)

        // The app was closed since.
        posting().deleted(deletion(of: changed.d))
        let next = try #require(BiteDraft.load(from: folder))
        #expect(next.d != changed.d && next.signed == nil)
        #expect(next.caption == "Stew" && next.video == Self.video)
        #expect(files() == ["1.mov", "draft.json"])
    }
}
