import Foundation
import Testing
@testable import wisp

/// Mirrors Sidecar's `test/tracking-params.test.js` (including dmnyc/sidecar#844
/// and dmnyc/zapcooking#15) and pins the `ComposeViewModel` offer contract:
/// tracking parameters are detected and offered for one-tap removal, never
/// silently stripped behind the user's back.
@MainActor
struct UrlTrackingCleanerTests {

    private func freshKeypair() -> Keypair {
        let priv = Schnorr.randomPrivkey()
        let pub = try! Schnorr.xonlyPubkey(privkey32: priv)
        return Keypair(privkey: Hex.encode(priv), pubkey: Hex.encode(pub))
    }

    private func composer(
        keypair: Keypair? = nil,
        mode: ComposeMode = .new,
        initialText: String = ""
    ) -> ComposeViewModel {
        let kp = keypair ?? freshKeypair()
        UserDefaults.standard.removeObject(forKey: "compose_autosave_new_\(kp.pubkey)")
        return ComposeViewModel(keypair: kp, mode: mode, initialText: initialText)
    }

    // MARK: - cleanTrackedUrl: core behavior

    @Test func utmTailComesOffAndRestDoesNotMove() {
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl(
                "https://example.com/a/b?id=7&utm_source=newsletter&utm_medium=email"
            ) == "https://example.com/a/b?id=7"
        )
        // Entire query was tracking — the question mark goes with it.
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://example.com/a?utm_campaign=x")
                == "https://example.com/a"
        )
        // Nothing to remove returns nil, not a copy.
        #expect(UrlTrackingCleaner.cleanTrackedUrl("https://example.com/a?id=7") == nil)
        #expect(UrlTrackingCleaner.cleanTrackedUrl("https://example.com/a") == nil)
    }

    @Test func outputIsInputMinusWholeParametersAndNothingElse() {
        let cases = [
            "https://example.com/path/with.dots/and-dashes?q=a%20b&utm_source=x",
            "https://example.com/?keep=%5Bbracketed%5D&fbclid=123",
            "https://example.com/p?a=1&utm_term=t&b=2&gclid=9&c=3",
            "https://user.example.com:8443/deep/path?x=1&utm_id=7",
        ]
        for raw in cases {
            let out = UrlTrackingCleaner.cleanTrackedUrl(raw)
            #expect(out != nil)
            guard let out else { continue }
            let rawQuery = String(raw.split(separator: "?", maxSplits: 1)[1])
            let rawParts = rawQuery.split(separator: "&").map(String.init)
            let outParts: [String]
            if let qIdx = out.firstIndex(of: "?") {
                outParts = out[out.index(after: qIdx)...].split(separator: "&").map(String.init)
            } else {
                outParts = []
            }
            for part in outParts {
                #expect(rawParts.contains(part))
            }
            #expect(outParts.count < rawParts.count)
            #expect(out.split(separator: "?").first == raw.split(separator: "?").first)
        }
    }

    @Test func encodingSurvivesWithoutReencoding() {
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://example.com/s?q=one%20two&utm_source=x")
                == "https://example.com/s?q=one%20two"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://example.com/s?q=a+b&fbclid=1")
                == "https://example.com/s?q=a+b"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://example.com/s?q=[raw]&fbclid=1")
                == "https://example.com/s?q=[raw]"
        )
    }

    @Test func fragmentAndParameterOrderStayIntact() {
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl(
                "https://docs.example.com/guide?utm_source=x&v=2#installation"
            ) == "https://docs.example.com/guide?v=2#installation"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://example.com/?z=1&utm_medium=m&a=2")
                == "https://example.com/?z=1&a=2"
        )
        // A `?` inside a `#fragment` is not a query string.
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://example.com/page#section?utm_source=x")
                == nil
        )
    }

    @Test func pathIsNeverTouched() {
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://example.com/ref=abc123/page?utm_source=x")
                == "https://example.com/ref=abc123/page"
        )
        #expect(UrlTrackingCleaner.cleanTrackedUrl("https://example.com/utm_source/page") == nil)
    }

    @Test func globalTrackingParamsPrefixesAndCaseInsensitivity() {
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl(
                "https://example.com/p?ScCid=1&UTM_MARKETING_TACTIC=abc&pk_campaign=z&piwik_kwd=q&mtm_cid=1&hsa_acc=2&keep=1"
            ) == "https://example.com/p?keep=1"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl(
                "https://example.com/p?mc_cid=1&mc_eid=2&mkt_tok=3&_hsenc=4&_ga=5&guccounter=1&fb_ref=x&srsltid=9"
            ) == "https://example.com/p"
        )
        // Percent-encoded parameter name is still recognized.
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://example.com/p?%75tm_source=x&id=1")
                == "https://example.com/p?id=1"
        )
        // Stray % does not crash and stays intact.
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://example.com/p?bad%ZZ=1&utm_source=x")
                == "https://example.com/p?bad%ZZ=1"
        )
    }

    // MARK: - Host-scoped rules (including dmnyc/sidecar#844 YouTube ?is=)

    @Test func hostScopedParamsOnlyStripOnOwningHost() {
        // x.com / twitter.com `s` and `t`
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://x.com/someone/status/123?s=20&t=AbCd")
                == "https://x.com/someone/status/123"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://twitter.com/someone/status/123?s=20&t=AbCd")
                == "https://twitter.com/someone/status/123"
        )
        #expect(UrlTrackingCleaner.cleanTrackedUrl("https://example.com/search?s=20&t=AbCd") == nil)

        // YouTube `si` and newer `is` (dmnyc/sidecar#844, dmnyc/zapcooking#15)
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://www.youtube.com/watch?v=dQw4w9WgXcQ&si=xyz")
                == "https://www.youtube.com/watch?v=dQw4w9WgXcQ"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://youtu.be/dQw4w9WgXcQ?si=xyz&t=43")
                == "https://youtu.be/dQw4w9WgXcQ?t=43"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://youtu.be/myzwHDf3NhY?is=OtazFbXqgHhK-62q")
                == "https://youtu.be/myzwHDf3NhY"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl(
                "https://www.youtube.com/watch?v=myzwHDf3NhY&is=OtazFbXqgHhK-62q&t=12"
            ) == "https://www.youtube.com/watch?v=myzwHDf3NhY&t=12"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl(
                "https://m.youtube.com/watch?v=abc&pp=1&feature=shared&kw=foo"
            ) == "https://m.youtube.com/watch?v=abc"
        )
        // `is=` on non-YouTube hosts (e.g. Discord CDN signed URLs) stays intact.
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl(
                "https://cdn.discordapp.com/attachments/1/2/a.png?ex=1&is=2&hm=3"
            ) == nil
        )
        // Spoofed suffix domain does not match youtube.com.
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://notyoutube.com/watch?v=1&si=xyz&is=abc")
                == nil
        )

        // Spotify, TikTok, Reddit, LinkedIn
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://open.spotify.com/track/123?si=abc&nd=1&nd_lfid=2")
                == "https://open.spotify.com/track/123"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl(
                "https://www.tiktok.com/@chef/video/1?is_from_webapp=1&sender_device=pc&_r=1&_t=2"
            ) == "https://www.tiktok.com/@chef/video/1"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl(
                "https://www.reddit.com/r/cooking/comments/1/x/?share_id=a&rdt=1&correlation_id=2&ref_source=3&ref_campaign=4"
            ) == "https://www.reddit.com/r/cooking/comments/1/x/"
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://www.linkedin.com/in/someone/?trk=abc&trackingId=def")
                == "https://www.linkedin.com/in/someone/"
        )
    }

    @Test func amazonAffiliateTagIsDeliberatelyLeftAlone() {
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl("https://www.amazon.com/dp/B000?tag=someone-20")
                == nil
        )
        #expect(
            UrlTrackingCleaner.cleanTrackedUrl(
                "https://www.amazon.com/dp/B000?tag=someone-20&utm_source=x"
            ) == "https://www.amazon.com/dp/B000?tag=someone-20"
        )
    }

    @Test func onlyHttpAndHttpsAreTouched() {
        #expect(UrlTrackingCleaner.cleanTrackedUrl("nostr:npub1abc?utm_source=x") == nil)
        #expect(UrlTrackingCleaner.cleanTrackedUrl("mailto:someone@example.com?utm_source=x") == nil)
        #expect(UrlTrackingCleaner.cleanTrackedUrl("not a url at all") == nil)
        #expect(UrlTrackingCleaner.cleanTrackedUrl("") == nil)
        #expect(UrlTrackingCleaner.cleanTrackedUrl("https://?utm_source=x") == nil)
    }

    // MARK: - trimUrlTail & findTrackedUrls

    @Test func trailingPunctuationBelongsToSentenceNotLink() {
        #expect(
            UrlTrackingCleaner.trimUrlTail("https://example.com/a?utm_source=x.")
                == "https://example.com/a?utm_source=x"
        )
        #expect(UrlTrackingCleaner.trimUrlTail("https://example.com/a),") == "https://example.com/a")
        #expect(
            UrlTrackingCleaner.trimUrlTail("https://en.wikipedia.org/wiki/Foo_(bar)")
                == "https://en.wikipedia.org/wiki/Foo_(bar)"
        )
        #expect(
            UrlTrackingCleaner.trimUrlTail("https://en.wikipedia.org/wiki/Foo_(bar)?utm_source=x).")
                == "https://en.wikipedia.org/wiki/Foo_(bar)?utm_source=x"
        )
    }

    @Test func findingTrackedUrlsInProse() {
        let hits = UrlTrackingCleaner.findTrackedUrls(
            in: "read this https://example.com/a?utm_source=x. and this https://example.com/b?id=1"
        )
        #expect(hits == [
            TrackedUrlMatch(
                raw: "https://example.com/a?utm_source=x",
                clean: "https://example.com/a"
            )
        ])
        #expect(UrlTrackingCleaner.findTrackedUrls(in: "nothing here").isEmpty)
        #expect(UrlTrackingCleaner.findTrackedUrls(in: "").isEmpty)
    }

    @Test func longestFirstSoPrefixUrlCannotSpliceLongerUrl() {
        let input = "https://example.com/a?utm_source=x https://example.com/a?utm_source=xy&id=1"
        let hits = UrlTrackingCleaner.findTrackedUrls(in: input)
        #expect(hits.count == 2)
        #expect(hits[0].raw.count >= hits[1].raw.count)
        #expect(
            UrlTrackingCleaner.cleanAllTrackedUrls(in: input)
                == "https://example.com/a https://example.com/a?id=1"
        )
    }

    @Test func duplicateLinkIsOfferedOnceAndCleanedEverywhere() {
        let dup = "https://example.com/a?utm_source=x"
        let text = "\(dup) and again \(dup)"
        let hits = UrlTrackingCleaner.findTrackedUrls(in: text)
        #expect(hits.count == 1)
        #expect(
            UrlTrackingCleaner.cleanAllTrackedUrls(in: text)
                == "https://example.com/a and again https://example.com/a"
        )
    }

    @Test func offerLabelSpeaksCountOnlyWhenMoreThanOne() {
        #expect(UrlTrackingCleaner.offerLabel(count: 1) == "Remove tracking tags")
        #expect(UrlTrackingCleaner.offerLabel(count: 2) == "Remove tracking tags from 2 links")
        #expect(UrlTrackingCleaner.offerLabel(count: 5) == "Remove tracking tags from 5 links")
    }

    // MARK: - ComposeViewModel integration

    @Test func offeredNeverAutoStrippedOnInputOrSeedOrDraftRestore() {
        let tracked = "Check out https://youtu.be/myzwHDf3NhY?is=OtazFbXqgHhK-62q!"

        // 1. Live input / paste never rewrites the text automatically.
        let vm = composer()
        vm.updateContent(tracked)
        #expect(vm.content == tracked)
        #expect(vm.trackedUrls.count == 1)
        #expect(vm.trackedUrls[0].clean == "https://youtu.be/myzwHDf3NhY")

        // 2. Seeded initialText (share extension / Share in Note) offers without rewriting.
        let seeded = composer(initialText: tracked)
        #expect(seeded.content == tracked)
        #expect(seeded.trackedUrls.count == 1)

        // 3. Local autosave restore surfaces the offer on reopen without rewriting.
        let kp = freshKeypair()
        let first = composer(keypair: kp)
        first.updateContent(tracked)
        first.writeLocalAutosave()
        let restored = ComposeViewModel(keypair: kp, mode: .new)
        #expect(restored.content == tracked)
        #expect(restored.trackedUrls.count == 1)
    }

    @Test func removeTrackingTagsCleansInOneTapAndIsIdempotent() {
        let vm = composer()
        vm.updateContent(
            "Video https://youtu.be/myzwHDf3NhY?is=OtazFbXqgHhK-62q and recipe https://zap.cooking/r?utm_source=ig&id=7."
        )
        #expect(vm.trackedUrls.count == 2)

        vm.removeTrackingTags()
        #expect(
            vm.content == "Video https://youtu.be/myzwHDf3NhY and recipe https://zap.cooking/r?id=7."
        )
        #expect(vm.trackedUrls.isEmpty)

        // Second tap is a no-op.
        vm.removeTrackingTags()
        #expect(
            vm.content == "Video https://youtu.be/myzwHDf3NhY and recipe https://zap.cooking/r?id=7."
        )
    }

    @Test func editingTrackedLinkAwayRetiresOffer() {
        let vm = composer()
        vm.updateContent("https://youtu.be/myzwHDf3NhY?is=abc")
        #expect(vm.trackedUrls.count == 1)

        vm.updateContent("https://youtu.be/myzwHDf3NhY")
        #expect(vm.trackedUrls.isEmpty)
    }

    @Test func removeTrackingTagsPreservesMentionsAndHashtags() {
        let vm = composer()
        vm.mentions = [InsertedMention(displayName: "Alice", pubkey: String(repeating: "a", count: 64))]
        vm.updateContent("Hey @Alice watch https://youtu.be/myzwHDf3NhY?si=xyz #foodstr")
        #expect(vm.trackedUrls.count == 1)

        vm.removeTrackingTags()
        #expect(vm.content == "Hey @Alice watch https://youtu.be/myzwHDf3NhY #foodstr")
        #expect(vm.mentions.count == 1)
        #expect(vm.hashtags == ["foodstr"])
        #expect(vm.trackedUrls.isEmpty)
    }

    @Test func mediaUrlWithTrackingInteractsCleanlyWithAttachOffer() {
        let raw = "https://example.com/pancakes.jpg?utm_source=ig"
        let clean = "https://example.com/pancakes.jpg"

        // Cleaning first updates the attach offer to the clean URL.
        let vm1 = composer()
        vm1.updateContent(raw)
        #expect(vm1.trackedUrls.count == 1)
        #expect(vm1.attachOffers == [raw])

        vm1.removeTrackingTags()
        #expect(vm1.trackedUrls.isEmpty)
        #expect(vm1.attachOffers == [clean])

        // Attaching first removes the line from content and retires the tracking offer.
        let vm2 = composer()
        vm2.updateContent(raw)
        vm2.attachUrl(raw)
        #expect(vm2.attachOffers.isEmpty)
        #expect(vm2.trackedUrls.isEmpty)
    }
}
