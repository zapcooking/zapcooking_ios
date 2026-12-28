import Foundation
import Testing
@testable import wisp

/// Characterization of `OnlyFoodFilter` against Android `OnlyFoodFilterTest`.
struct OnlyFoodFilterTests {

    private let now = 1_000_000

    private struct Config {
        var blocked: Set<String> = OnlyFoodFilter.blockedPubkeys
        var userBlocked: Set<String> = []
        var mutedWords: Set<String> = []
        var mutedThreads: Set<String> = []
        var deletedIds: Set<String> = []
        var wotEnabled = false
        var networkReady = false
        var currentUser = "me"
        var qualified: Set<String> = []
        var foodSeed: Set<String> = []
    }

    private func filter(_ cfg: Config) -> OnlyFoodFilter {
        let now = self.now
        let userBlocked = cfg.userBlocked
        let mutedWords = cfg.mutedWords
        let mutedThreads = cfg.mutedThreads
        let deletedIds = cfg.deletedIds
        let wotEnabled = cfg.wotEnabled
        let networkReady = cfg.networkReady
        let currentUser = cfg.currentUser
        let qualified = cfg.qualified
        let foodSeed = cfg.foodSeed
        return OnlyFoodFilter(
            nowSeconds: { now },
            blockedPubkeys: cfg.blocked,
            isUserBlocked: { userBlocked.contains($0) },
            containsMutedWord: { content in
                guard !mutedWords.isEmpty else { return false }
                let lower = content.lowercased()
                return mutedWords.contains { lower.contains($0) }
            },
            isThreadMuted: { mutedThreads.contains($0) },
            isDeleted: { deletedIds.contains($0) },
            isWotFiltered: { pk in
                if !wotEnabled { return false }
                if !networkReady { return false }
                if pk == currentUser { return false }
                if qualified.contains(pk) { return false }
                if foodSeed.contains(pk) { return false }
                return true
            },
            // The made-up copies here aren't signed; RepostedPostTests covers that.
            repostedCopy: { NostrEvent.fromJSON($0.content) }
        )
    }

    private func ev(
        _ id: String,
        pubkey: String = "good",
        createdAt: Int? = nil,
        content: String = "",
        tags: [[String]] = []
    ) -> NostrEvent {
        NostrEvent(
            id: id,
            pubkey: pubkey,
            kind: 1,
            createdAt: createdAt ?? now - 100,
            tags: tags,
            content: content,
            sig: ""
        )
    }

    @Test func rejectReasons_areCorrectAndOrdered() {
        let cfg = Config(
            userBlocked: ["ub"],
            mutedWords: ["bad"],
            mutedThreads: ["root-muted"],
            deletedIds: ["del"]
        )
        let f = filter(cfg)
        #expect(f.decideKind1(ev("fut", createdAt: now + 100)) == .futureDated)
        #expect(f.decideKind1(ev("b", pubkey: OnlyFoodFilter.blockedPubkeys.first!)) == .blockedPubkey)
        #expect(f.decideKind1(ev("u", pubkey: "ub")) == .userBlocked)
        #expect(f.decideKind1(ev("del")) == .deleted)
        #expect(f.decideKind1(ev("w", content: "so bad")) == .mutedWord)
        #expect(f.decideKind1(ev("root-muted")) == .threadMuted)
        #expect(f.decideKind1(ev("ok", content: "tasty")) == .accept)
    }

    /// Their own notes, and someone else's repost of one.
    @Test func blocksTheThreeSpamAccounts() throws {
        let f = filter(Config())
        for pubkey in [
            "3c0102537468870c595b65aac0e15869d18e268c055ad044c0aa40db5222b903",
            "22cdf49c0c0b39ab4d7eafb500e1ca69efa7a0c91edf418d9a848b6f18997a67",
            "e859f7912433cf3d3551e07dc31f9c964d4b464e3ff1449ddf0c2fbf8abc8d7f",
        ] {
            #expect(f.decideKind1(ev("spam", pubkey: pubkey, content: "food")) == .blockedPubkey)
            #expect(f.decidePoll(ev("spam", pubkey: pubkey, content: "food")) == .blockedPubkey)
            let inner: [String: Any] = [
                "id": "spam", "pubkey": pubkey, "kind": 1, "created_at": now - 100,
                "tags": [[String]](), "content": "food", "sig": ""
            ]
            let json = String(decoding: try JSONSerialization.data(withJSONObject: inner), as: UTF8.self)
            let repost = NostrEvent(
                id: "repost", pubkey: "good", kind: 6, createdAt: now - 50,
                tags: [], content: json, sig: ""
            )
            #expect(f.decideRepost(repost).decision == .blockedPubkey)
        }
    }

    /// Notes, polls and reposts, for every account on the list.
    @Test func letterCaseInAKeyDoesntMatter() throws {
        let f = filter(Config())
        for key in OnlyFoodFilter.blockedPubkeys.map({ $0.uppercased() }) {
            #expect(f.decideKind1(ev("spam", pubkey: key, content: "food")) == .blockedPubkey)
            #expect(f.decidePoll(ev("spam", pubkey: key, content: "food")) == .blockedPubkey)
            let inner: [String: Any] = [
                "id": "spam", "pubkey": key, "kind": 1, "created_at": now - 100,
                "tags": [[String]](), "content": "food", "sig": ""
            ]
            let json = String(decoding: try JSONSerialization.data(withJSONObject: inner), as: UTF8.self)
            let repost = NostrEvent(
                id: "repost", pubkey: "good", kind: 6, createdAt: now - 50,
                tags: [], content: json, sig: ""
            )
            #expect(f.decideRepost(repost).decision == .blockedPubkey)
        }
    }

    @Test func structuralSpam_boundaries() {
        let f = filter(Config())
        let p = { (n: Int) in (0..<n).map { ["p", "p\($0)"] } }
        let t = { (n: Int) in (0..<n).map { ["t", "t\($0)"] } }
        #expect(f.decideKind1(ev("p24", tags: p(24))) == .accept)
        #expect(f.decideKind1(ev("p25", tags: p(25))) == .structuralSpam)
        // #84: the cap is 20 — the 6–20 band is genuine food posts, 100+ is aggregators.
        let cap = OnlyFoodFilter.maxHashtags
        #expect(cap == 20)
        let c = { (n: Int) in (0..<n).map { "#c\($0)" }.joined(separator: " ") }
        #expect(f.decideKind1(ev("t7", tags: t(7))) == .accept, "the 6–20 band shows")
        #expect(f.decideKind1(ev("t20", tags: t(cap))) == .accept)
        #expect(f.decideKind1(ev("t21", tags: t(cap + 1))) == .structuralSpam)
        #expect(f.decideKind1(ev("c20", content: c(cap))) == .accept)
        #expect(f.decideKind1(ev("c21", content: c(cap + 1))) == .structuralSpam)
        #expect(f.decideKind1(ev("t100", tags: t(100))) == .structuralSpam, "aggregators stay blocked")
    }

    @Test func wot_isNoOp_whenNetworkNotReady() {
        let cfg = Config(wotEnabled: true, networkReady: false)
        #expect(filter(cfg).decideKind1(ev("stranger", pubkey: "stranger", content: "food")) == .accept)
    }

    @Test func wot_dropsStranger_onlyWhenEnabledAndReady() {
        let ready = Config(
            wotEnabled: true,
            networkReady: true,
            qualified: ["friend"],
            foodSeed: ["seeded"]
        )
        let f = filter(ready)
        #expect(f.decideKind1(ev("s", pubkey: "stranger", content: "food")) == .wotFiltered)
        #expect(f.decideKind1(ev("f", pubkey: "friend", content: "food")) == .accept)
        #expect(f.decideKind1(ev("seed", pubkey: "seeded", content: "food")) == .accept)
        #expect(f.decideKind1(ev("me", pubkey: "me", content: "food")) == .accept)
    }

    @Test func replies_areDropped() {
        let f = filter(Config())
        let reply = ev("reply", content: "food", tags: [["e", "root1", "", "reply"], ["p", "x"]])
        #expect(f.decideKind1(reply) == .reply)
    }

    /// The live hook reads `OnlyFoodWotGate`, which is `.off` until a load
    /// refreshes it with the toggle on — so by default it drops nobody.
    @Test func live_wotGateIsOffByDefault() {
        let f = OnlyFoodFilter.live()
        #expect(f.isWotFiltered("stranger") == false)
    }
}
