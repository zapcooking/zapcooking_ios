import Foundation
import Testing
@testable import wisp

/// Spec PR 2, loading (L1 to L18).
@MainActor
struct PlannerLoadingTests {

    private let week = PlannerWorld.week
    private let nextWeek = "2026-W51"
    private let a = "wss://a.example.com", b = "wss://b.example.com", c = "wss://c.example.com"
    private let purple = "wss://purplepag.es", wine = "wss://nostr.wine"

    private func isNotConfirmed(_ state: PlannerWeekState?) -> Bool {
        if case .notConfirmed = state { return true }
        return false
    }
    private func isEmpty(_ state: PlannerWeekState?) -> Bool {
        if case .empty = state { return true }
        return false
    }
    private func isLoaded(_ state: PlannerWeekState?) -> Bool {
        if case .loaded = state { return true }
        return false
    }
    private func isLocked(_ state: PlannerWeekState?) -> Bool {
        if case .decryptFailed = state { return true }
        return false
    }

    @Test("L1: no relay answers", arguments: [true, false])
    func noAnswer(connected: Bool) async throws {
        let world = PlannerWorld(defaults: connected ? .silent : .down)
        let store = world.store(try world.account())
        await world.time.finish { await store.load() }
        #expect(store.weeks[week] == .notConfirmed(nil))
        #expect(!store.edit(week, .text(.mon, .dinner, "Soup")))
        await world.time.run(30)
        #expect(world.published.isEmpty)
        #expect(!store.hasUnsaved)
    }

    @Test("L2: only relays that refuse these records answer")
    func onlyRefusingRelays() async throws {
        let world = PlannerWorld(own: [
            FakeRelay("wss://nos.lol", .silent), FakeRelay("wss://relay.primal.net", .silent),
            FakeRelay(purple, .answers), FakeRelay(wine, .answers),
        ])
        let store = world.store(try world.account())
        await world.time.finish { await store.load() }
        #expect(store.weeks[week] == .notConfirmed(nil))
    }

    @Test("L3: relays confirm there is nothing")
    func confirmedEmpty() async throws {
        let world = PlannerWorld()
        let store = world.store(try world.account())
        await world.time.finish { await store.load() }
        #expect(isEmpty(store.weeks[week]))
        #expect(store.edit(week, .text(.mon, .dinner, "Soup")))
    }

    @Test("L4: the plan arrives, but the read never finishes")
    func stalls() async throws {
        let world = PlannerWorld(defaults: .silent)
        let me = try world.account()
        let relay = try #require(world.relays["wss://nos.lol"])
        relay.reading = .stalls
        relay.records = [try await world.record(me, at: 100, .text(.mon, .dinner, "Soup"))]
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(isNotConfirmed(store.weeks[week]))
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Soup")
        #expect(!store.edit(week, .text(.tue, .dinner, "Rice")))
    }

    @Test("L5: finding one week says nothing about another")
    func weeksAreJudgedSeparately() async throws {
        let world = PlannerWorld(own: [FakeRelay(a, .answers), FakeRelay(c, .down)])
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Soup")), on: [a])
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(isLoaded(store.weeks[week]))
        #expect(store.weeks[nextWeek] == .notConfirmed(nil))
    }

    @Test("L6: the newest version wins, then the lowest id")
    func newestWins() async throws {
        let world = PlannerWorld(own: [FakeRelay(a, .answers), FakeRelay(b, .answers)])
        let me = try world.account()
        world.put(try await world.record(me, at: 200, .text(.mon, .dinner, "New")), on: [a])
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old")), on: [b])
        let one = try await world.record(me, nextWeek, at: 300, .text(.mon, .dinner, "One"))
        let two = try await world.record(me, nextWeek, at: 300, .text(.mon, .dinner, "Two"))
        world.put(one, on: [a])
        world.put(two, on: [b])
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "New")
        #expect(store.weeks[nextWeek]?.plan?.text(.mon, .dinner) == (one.id < two.id ? "One" : "Two"))
    }

    @Test("L7: a newer device copy beats every relay")
    func newerDeviceCopy() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old")))
        world.device[me.pubkey] = [week: try await world.record(me, at: 200, .text(.mon, .dinner, "New"))]
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(isLoaded(store.weeks[week]))
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "New")
    }

    @Test("L8: only the device has it", arguments: [true, false])
    func onlyOnDevice(allFinish: Bool) async throws {
        // Two of three is enough to call a week empty, but not to trust this copy.
        let world = PlannerWorld(own: [
            FakeRelay(a, .answers), FakeRelay(b, .answers), FakeRelay(c, allFinish ? .answers : .down),
        ])
        let me = try world.account()
        world.device[me.pubkey] = [week: try await world.record(me, at: 200, .text(.mon, .dinner, "Mine"))]
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Mine")
        #expect(store.weeks[week]?.canMutate == allFinish)
        #expect(isEmpty(store.weeks[nextWeek]))
    }

    @Test("Only an extra relay has it: same rule as the device copy", arguments: [true, false])
    func onlyOnExtraRelay(allFinish: Bool) async throws {
        let world = PlannerWorld(own: [
            FakeRelay(a, .answers), FakeRelay(b, .answers), FakeRelay(c, allFinish ? .answers : .down),
        ])
        let me = try world.account()
        world.relays["wss://nos.lol"]?.reading = .answers
        world.put(try await world.record(me, at: 200, .text(.mon, .dinner, "Mine")), on: ["wss://nos.lol"])
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Mine")
        #expect(store.weeks[week]?.canMutate == allFinish)
    }

    @Test("L9: records with a bad signature or another author are ignored")
    func badRecords() async throws {
        let world = PlannerWorld()
        let me = try world.account(), other = try world.account()
        let good = try await world.record(me, at: 100, .text(.mon, .dinner, "Mine"))
        let later = try await world.record(me, at: 300, .text(.mon, .dinner, "Forged"))
        let forged = NostrEvent(id: later.id, pubkey: later.pubkey, kind: later.kind, createdAt: later.createdAt,
                                tags: later.tags, content: later.content, sig: good.sig)
        let redated = NostrEvent(id: good.id, pubkey: good.pubkey, kind: good.kind, createdAt: 900,
                                 tags: good.tags, content: good.content, sig: good.sig)
        let theirs = try await world.record(other, at: 400, .text(.mon, .dinner, "Theirs"))
        for event in [good, forged, redated, theirs] { world.put(event) }
        // A bad record isn't a find, so it can't help a read count as complete.
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Mine")
        #expect(world.device[me.pubkey]?[week]?.id == good.id)
        #expect(world.device[other.pubkey] == nil)

        let onlyBad = PlannerWorld(own: [FakeRelay(a, .answers), FakeRelay(b, .answers), FakeRelay(c, .answers)])
        onlyBad.signedIn = [me.pubkey]
        onlyBad.put(forged, on: [a])
        let second = onlyBad.store(me)
        await onlyBad.time.finish { await second.load() }
        #expect(isEmpty(second.weeks[week]))
    }

    @Test("L10: a record that can't be read is locked, never empty", arguments: ["[]", "not json", #"{"days":[]}"#])
    func locked(plaintext: String) async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.raw(me, at: 100, plaintext))
        world.put(try await world.record(me, nextWeek, at: 100, .text(.mon, .dinner, "Fine")))
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(isLocked(store.weeks[week]))
        #expect(!store.edit(week, .text(.mon, .dinner, "Soup")))
        #expect(isLoaded(store.weeks[nextWeek]))
        #expect(isEmpty(store.weeks["2026-W49"]))
    }

    @Test("L10: content that can't be decrypted is locked")
    func undecryptable() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await MealPlanCrypto.signer.sign(me, MealPlanEvents.tags(for: week), "garbage", 100))
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(isLocked(store.weeks[week]))
    }

    @Test("L11: a newer app's week is read-only")
    func readOnly() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Soup")) { $0["schemaVersion"] = .int(2) })
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Soup")
        for edit: PlannerEdit in [.text(.mon, .lunch, "x"), .clearSlot(.mon, .dinner), .dayNotes(.mon, "x"),
                                  .weekNotes("x"), .fillSlot(.sun, .snack, PlannerMutations.textSlot("x"))] {
            #expect(!store.edit(week, edit))
        }
        await world.time.run(30)
        #expect(world.published.isEmpty)
    }

    @Test("L12: a failed refresh leaves a loaded or empty week alone")
    func failedRefresh() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Soup")))
        let store = world.store(me)
        await world.time.finish { await store.load() }
        for relay in world.relays.values { relay.reading = .silent }
        await world.time.finish { await store.refresh() }
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "Soup")
        #expect(store.weeks[week]?.canMutate == true)
        #expect(isEmpty(store.weeks[nextWeek]))
        #expect(store.refreshFailed == ["2026-W49", week, nextWeek])

        for relay in world.relays.values { relay.reading = .answers }
        await world.time.finish { await store.refresh() }
        #expect(store.refreshFailed.isEmpty)
    }

    @Test("L13: refused, asked for a login, and finished twice")
    func relayAnswers() async throws {
        let relays = [FakeRelay(a, .refuses), FakeRelay(b, .wantsLogin), FakeRelay(c, .answersTwice)]
        let world = PlannerWorld(own: relays)
        let me = try world.account()
        let reader = world.environment.reader
        func read(_ urls: [String]) async -> PlannerWeekRead? {
            await world.time.finish {
                await reader.read(weeks: [week], author: me.pubkey,
                                  relays: PlannerRelays(own: urls, extra: []), everyRelay: false)
            }?[week]
        }
        #expect(await read([a])?.complete == false)
        #expect(await read([b])?.complete == false)
        #expect(await read([c])?.complete == true)
        // Finishing twice doesn't count for two relays.
        #expect(await read([a, b, c])?.complete == false)
    }

    @Test("L14: the lookup of the cook's relays got no answer")
    func relayLookupFails() async throws {
        let world = PlannerWorld()
        world.writeRelays = nil
        let store = world.store(try world.account())
        await world.time.finish { await store.load() }
        #expect(store.weeks[week] == .notConfirmed(nil))
        #expect(world.requests.isEmpty)
    }

    @Test("L15: asks for exact weeks, so other records can't crowd them out")
    func exactRequest() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        for i in 0..<600 {
            world.relays["wss://nos.lol"]?.records.append(try await MealPlanCrypto.signer.sign(me, [["d", "other-\(i)"]], "", 900 + i))
        }
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Soup")))
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(isLoaded(store.weeks[week]))
        #expect(world.requests.count == 1)
        let filter = try #require(world.requests.first?.filter)
        #expect(filter.kinds == [30078])
        #expect(filter.authors == [me.pubkey])
        #expect(Set(filter.dTags ?? []) == ["mealplan-2026-W49", "mealplan-2026-W50", "mealplan-2026-W51"])
        #expect(filter.limit == nil)
    }

    @Test("L16: pantry is never contacted", arguments: [true, false])
    func neverPantry(alone: Bool) async throws {
        let pantry = FakeRelay("wss://pantry.zap.cooking", .answers)
        let world = PlannerWorld(own: alone ? [pantry] : [pantry, FakeRelay(a, .answers)])
        for url in RelayDefaults.defaults { world.relays[url]?.reading = .answers }
        world.writeRelays = (alone ? [] : [a]) + ["wss://Pantry.zap.cooking/"]
        let store = world.store(try world.account())
        await world.time.finish { await store.load() }
        #expect(store.edit(week, .text(.mon, .dinner, "Soup")))
        await world.time.finish { await store.flush() }
        #expect(world.published.count == 1)
        #expect(pantry.readCount == 0)
        #expect(pantry.publishCount == 0)
        #expect(world.relays["wss://nos.lol"]?.publishCount == (alone ? 1 : 0))
    }

    @Test("L17: the same record is never decrypted twice")
    func decryptsOnce() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Soup")))
        let store = world.store(me)
        await world.time.finish { await store.load() }
        await world.time.finish { await store.refresh() }
        #expect(world.decrypted.count == 1)
    }

    @Test("A refused decrypt isn't asked again until the cook taps Try again")
    func refusedDecrypt() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Soup")))
        world.signerRefuses = true
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(isLocked(store.weeks[week]))
        await world.time.finish { await store.refresh() }
        await world.time.finish { await store.resume() }
        #expect(world.decrypted.count == 1)
        world.signerRefuses = false
        await world.time.finish { await store.retry(week) }
        #expect(isLoaded(store.weeks[week]))
        #expect(world.decrypted.count == 2)
    }

    @Test("The visible week is decrypted first")
    func visibleFirst() async throws {
        let world = PlannerWorld()
        let me = try world.account()
        let visible = try await world.record(me, nextWeek, at: 100, .text(.mon, .dinner, "b"))
        for id in ["2026-W52", week] { world.put(try await world.record(me, id, at: 100, .text(.mon, .dinner, "a"))) }
        world.put(visible)
        let store = world.store(me, week: nextWeek)
        await world.time.finish { await store.load() }
        #expect(world.decrypted.count == 3)
        #expect(world.decrypted.first == visible.content)
    }

    @Test("Moving between weeks only fetches what isn't loaded")
    func navigation() async throws {
        let world = PlannerWorld()
        let store = world.store(try world.account())
        await world.time.finish { await store.load() }
        await world.time.finish { await store.goToWeek(nextWeek) }
        #expect(world.requests.last?.filter.dTags == ["mealplan-2026-W52"])
        await world.time.finish { await store.goToWeek(week) }
        #expect(world.requests.count == 2)
    }

    @Test("A week that wasn't confirmed is tried again when the cook returns to it")
    func triesNotConfirmedAgain() async throws {
        let world = PlannerWorld(defaults: .down)
        let store = world.store(try world.account())
        await world.time.finish { await store.load() }
        for relay in world.relays.values { relay.reading = .answers }
        await world.time.finish { await store.load() }
        #expect(isEmpty(store.weeks[week]))
    }

    @Test("A slow relay gets three more seconds once the read is complete, an extra one second")
    func graceTimes() async throws {
        let slow = FakeRelay(c, .answersAfter(2))
        let world = PlannerWorld(own: [FakeRelay(a, .answers), FakeRelay(b, .answers), slow])
        let me = try world.account()
        world.put(try await world.record(me, at: 100, .text(.mon, .dinner, "Old")), on: [a, b])
        world.put(try await world.record(me, at: 200, .text(.mon, .dinner, "New")), on: [c])
        let store = world.store(me)
        await world.time.finish { await store.load() }
        #expect(store.weeks[week]?.plan?.text(.mon, .dinner) == "New")

        let extra = PlannerWorld(own: [FakeRelay(a, .answers)])
        for url in RelayDefaults.defaults { extra.relays[url]?.reading = .silent }
        let second = extra.store(try extra.account())
        let started = extra.time.time
        await extra.time.finish { await second.load() }
        #expect(isEmpty(second.weeks[week]))
        #expect(extra.time.time - started < 1.5)
    }

    // MARK: - L18

    private static func reads(_ spec: String) -> [PlannerRelayRead] {
        let urls = ["NOS": "wss://nos.lol/", "PRIMAL": "wss://relay.primal.net/", "PURPLE": "wss://purplepag.es/",
                    "WINE": "wss://nostr.wine/"]
        return spec.split(separator: " ").map { item in
            let parts = item.split(separator: ":").map(String.init)
            return PlannerRelayRead(url: urls[parts[0]] ?? "wss://\(parts[0].lowercased()).example/",
                                    done: ["has", "none"].contains(parts[1]), found: ["has", "partial"].contains(parts[1]))
        }
    }

    /// Web's cases, from `ownRecords.test.ts`.
    @Test("L18: matches web's isComplete", arguments: [
        ("NOS:silent PRIMAL:silent PURPLE:none WINE:none", false),
        ("NOS:silent PURPLE:none WINE:none", false),
        ("NOS:none PRIMAL:none PURPLE:none WINE:none", true),
        ("NOS:silent PRIMAL:none PURPLE:none WINE:none", true),
        ("NOS:none PRIMAL:silent PURPLE:none WINE:none", true),
        ("NOS:has PRIMAL:silent PURPLE:none WINE:none", true),
        ("NOS:partial PRIMAL:silent PURPLE:none WINE:none", false),
        ("NOS:has PRIMAL:has PURPLE:silent WINE:silent", true),
        ("NOS:silent WINE:has", true),
        ("WINE:none", true),
        ("A:silent B:silent C:none D:none", false),
        ("A:none B:silent", false),
        ("A:silent B:none C:none D:none", true),
        ("A:has B:silent C:silent D:none", false),
        ("A:has B:silent C:none D:none", true),
        ("A:silent B:silent", false),
    ])
    func isComplete(spec: String, expected: Bool) {
        #expect(PlannerRelays.isComplete(Self.reads(spec)) == expected)
    }

    @Test("The device copy keeps the newest, per account, and goes with the account")
    func deviceCopy() async throws {
        let defaults = try #require(UserDefaults(suiteName: "planner-device-copy-test"))
        defaults.removePersistentDomain(forName: "planner-device-copy-test")
        defer { defaults.removePersistentDomain(forName: "planner-device-copy-test") }
        let world = PlannerWorld()
        let me = try world.account(), other = try world.account()
        let old = try await world.record(me, at: 100, .text(.mon, .dinner, "Shakshuka"))
        let new = try await world.record(me, at: 200, .text(.mon, .dinner, "Shakshuka"))
        MealPlanDeviceCopy.keep(new, defaults: defaults)
        MealPlanDeviceCopy.keep(old, defaults: defaults)
        MealPlanDeviceCopy.keep(try await world.record(me, nextWeek, at: 100), defaults: defaults)
        MealPlanDeviceCopy.keep(try await world.record(other, at: 100), defaults: defaults)
        #expect(MealPlanDeviceCopy.load(me.pubkey, defaults: defaults).mapValues(\.createdAt) == [week: 200, nextWeek: 100])
        #expect(MealPlanDeviceCopy.load(me.pubkey, defaults: defaults)[week]?.hasValidSignature() == true)
        let stored = defaults.stringArray(forKey: MealPlanDeviceCopy.key(me.pubkey)) ?? []
        #expect(!stored.joined().contains("Shakshuka"))
        AccountDeletion.sweepDefaults(pubkey: me.pubkey, defaults: defaults)
        #expect(MealPlanDeviceCopy.load(me.pubkey, defaults: defaults).isEmpty)
        #expect(MealPlanDeviceCopy.load(other.pubkey, defaults: defaults).count == 1)
    }
}
