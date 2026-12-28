import Foundation
import Testing
@testable import wisp

/// A change to a note or people list is signed before anything changes, and kept until a relay
/// has it. Another device's version wins. In the suite of the private parts, so the tests run
/// one at a time.
extension ListPrivatePartTests {

    @MainActor
    private struct Setup {
        let world: World
        let signer: FakeSigner
        let keypair: Keypair
        let lists: Lists
        var changes: ListChanges { lists.kind == .notes ? lists.notes.changes : lists.people.changes }
        func restarted() -> Setup { Setup(world: world, signer: signer, keypair: keypair, lists: world.open(as: keypair)) }
        func start() async { await lists.start() }
        func delete(_ list: String = "soups") async -> ListEditRefusal? {
            lists.kind == .notes
                ? await lists.notes.deleteList(dTag: list, keypair: keypair)
                : await lists.people.deleteList(dTag: list, keypair: keypair)
        }
        func create(_ name: String) async -> ListEditRefusal? {
            lists.kind == .notes
                ? await lists.notes.createList(name: name, keypair: keypair).refusal
                : await lists.people.createList(name: name, keypair: keypair).refusal
        }
        /// As when Lists opens.
        func sendAgain() async {
            if lists.kind == .notes { await lists.notes.sendWaiting(keypair: keypair) } else { await lists.people.sendWaiting(keypair: keypair) }
        }
    }

    /// The account has its key in a signer app, and the published list "soups" holds `a`.
    private func with(_ kind: Kind, isEmpty: Bool = false, _ test: (Setup) async throws -> Void) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let signer = FakeSigner(privkey: world.privkey, pubkey: world.keypair.pubkey)
        let keypair = world.remote(signer)
        if !isEmpty { try world.publishList("") }
        let setup = Setup(world: world, signer: signer, keypair: keypair, lists: world.open(as: keypair))
        await setup.start()
        try await test(setup)
    }

    private func eventually(_ done: () async -> Bool) async -> Bool {
        for _ in 0..<200 {
            if await done() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return false
    }

    /// Sent once, and the answer has arrived.
    private func sent(_ setup: Setup, _ count: Int = 1, _ here: SourceLocation = #_sourceLocation) async throws -> NostrEvent {
        #expect(await eventually { setup.world.sent.count >= count }, sourceLocation: here)
        try await Task.sleep(for: .milliseconds(50))
        #expect(setup.world.sent.count == count, sourceLocation: here)
        let event = try #require(setup.world.sent.last, sourceLocation: here)
        setup.world.sent = []
        return event
    }

    private var soups: Shown { Shown(name: "Soups", open: [Self.a], hidden: []) }

    // MARK: - Signed first

    @Test(arguments: Kind.allCases)
    func withoutASignature_nothingChanges(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.signer.set(signs: false)
            #expect(await setup.lists.add(Self.b, hidden: false) == .notSigned(.edit))
            #expect(await setup.lists.rename("Stews") == .notSigned(.edit))
            #expect(await setup.create("Cakes") == .notSigned(.create))
            #expect(await setup.delete() == .notSigned(.delete))
            setup.signer.set(encrypts: false)
            #expect(await setup.lists.add(Self.b, hidden: true) == .notSigned(.edit))
            for phone in [setup, setup.restarted()] {
                await phone.start()
                #expect(phone.lists.shown == soups)
                #expect((kind == .notes ? phone.lists.notes.lists.count : phone.lists.people.lists.count) == 1)
                #expect(phone.changes.waitingTags.isEmpty)
            }
            try await setup.world.nothingPublished()

            setup.signer.set()
            #expect(await setup.lists.add(Self.b, hidden: true) == nil)
            _ = try await sent(setup)
        }
    }

    @Test(arguments: Kind.allCases)
    func twoChangesToOneList_areMadeOneAfterTheOther(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.signer.waitToSign()
            let first = Task { await setup.lists.add(Self.b, hidden: false) }
            #expect(await eventually { setup.signer.signatures == 1 })
            #expect(setup.changes.isChanging("soups") && setup.lists.shown == soups)
            let second = Task { await setup.lists.rename("Stews") }
            try await Task.sleep(for: .milliseconds(50))
            #expect(setup.signer.signatures == 1)
            setup.signer.signFromNowOn()
            #expect(await first.value == nil)
            #expect(await second.value == nil)
            #expect(setup.lists.shown == Shown(name: "Stews", open: [Self.a, Self.b], hidden: []))
            #expect(!setup.changes.isChanging("soups"))
            let last = try await sent(setup, 2)
            #expect(last.tags.contains(["title", "Stews"]) && setup.world.entries(last) == [Self.a, Self.b])
        }
    }

    /// Made once more on the newer version, and refused if that happens again.
    @Test(arguments: Kind.allCases, [1, 2])
    func aVersionThatArrivesWhileSigning_isWhatTheChangeIsMadeOn(kind: Kind, times: Int) async throws {
        try await with(kind) { setup in
            setup.signer.waitToSign()
            let change = Task { await setup.lists.rename("Stews") }
            for time in 1...times {
                #expect(await eventually { setup.signer.signatures == time })
                let newer = try NostrEvent.sign(
                    privkey32: setup.world.privkey, pubkey: setup.keypair.pubkey, kind: kind.number, createdAt: 1_700_000_000 + time * 100,
                    tags: [["d", "soups"], ["title", "Soups"], [kind.tag, Self.c]], content: "")
                setup.world.events = [newer]
                await setup.start()
                setup.signer.signNow()
            }
            if times == 2 {
                setup.signer.signFromNowOn()
                #expect(await change.value == .notChecked)
                try await setup.world.nothingPublished()
                #expect(setup.lists.shown == Shown(name: "Soups", open: [Self.c], hidden: []))
            } else {
                #expect(await eventually { setup.signer.signatures == 2 })
                setup.signer.signFromNowOn()
                #expect(await change.value == nil)
                #expect(setup.world.entries(try await sent(setup)) == [Self.c])
            }
        }
    }

    @Test(arguments: Kind.allCases)
    func aDeletion_isAlsoMadeOnTheNewestVersion(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.signer.waitToSign()
            let change = Task { await setup.delete() }
            #expect(await eventually { setup.signer.signatures == 1 })
            #expect(setup.lists.shown == soups)
            let ahead = NostrClock.now() + 5000
            try setup.world.publishList("", at: ahead)
            await setup.start()
            setup.signer.signNow()
            #expect(await eventually { setup.signer.signatures == 2 })
            setup.signer.signFromNowOn()
            #expect(await change.value == nil)
            #expect(try await sent(setup).createdAt == ahead + 1)
            #expect(setup.lists.shown == nil)
        }
    }

    /// Two new lists with one name, and one with that name that arrives while the new one is signed.
    @Test(arguments: Kind.allCases, [false, true])
    func aNewList_neverTakesAnothersPlace(kind: Kind, arrives: Bool) async throws {
        try await with(kind, isEmpty: true) { setup in
            setup.signer.waitToSign()
            let first = Task { await setup.create("Soups") }
            #expect(await eventually { setup.signer.signatures == 1 })
            if arrives {
                try setup.world.publishList("")
                await setup.start()
                setup.signer.signNow()
                #expect(await eventually { setup.signer.signatures == 2 })
                setup.signer.signFromNowOn()
                #expect(await first.value == nil)
                #expect(ListChanges.dTag(of: try await sent(setup)) == "soups-2")
                #expect(setup.lists.shown == soups)
            } else {
                let second = Task { await setup.create("Soups") }
                #expect(await eventually { setup.signer.signatures == 2 })
                setup.signer.signFromNowOn()
                #expect(await first.value == nil)
                #expect(await second.value == nil)
                #expect(await eventually { setup.world.sent.count == 2 })
                #expect(Set(setup.world.sent.map { ListChanges.dTag(of: $0) }) == ["soups", "soups-2"])
                #expect(setup.signer.signatures == 2)
            }
        }
    }

    // MARK: - Kept until a relay has it

    @Test(arguments: Kind.allCases)
    func aChangeNoRelayTook_isSentAgain_theSameOne(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            let first = try await sent(setup)
            #expect(setup.changes.isWaiting("soups"))

            let restarted = setup.restarted()
            await restarted.start()
            #expect(restarted.lists.shown == Shown(name: "Soups", open: [Self.a, Self.b], hidden: []))
            #expect(try await sent(setup).id == first.id)
            #expect(restarted.changes.isWaiting("soups"))

            setup.world.accepts = true
            await restarted.sendAgain()
            #expect(try await sent(setup).id == first.id)
            #expect(!restarted.changes.isWaiting("soups") && restarted.changes.overruled == nil)
            #expect(setup.signer.signatures == 1)
            await restarted.sendAgain()
            await setup.restarted().start()
            try await setup.world.nothingPublished()
        }
    }

    /// The line about it doesn't flash while the first try is going on.
    @Test(arguments: Kind.allCases)
    func aChangeOnItsWay_doesNotCountAsWaiting(kind: Kind) async throws {
        try await with(kind) { setup in
            var during: Bool?
            setup.world.beforeAnswer = { during = setup.changes.isWaiting("soups") }
            #expect(await setup.lists.rename("Stews") == nil)
            _ = try await sent(setup)
            #expect(during == false && !setup.changes.isWaiting("soups"))
        }
    }

    @Test(arguments: Kind.allCases)
    func aNewerChange_replacesTheWaitingOne(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            _ = try await sent(setup)
            #expect(await setup.lists.rename("Stews") == nil)
            _ = try await sent(setup)
            setup.world.accepts = true
            await setup.restarted().start()
            let event = try await sent(setup)
            #expect(event.tags.contains(["title", "Stews"]) && setup.world.entries(event) == [Self.a, Self.b])
        }
    }

    /// Two changes within a second, and a version from a phone whose clock is ahead.
    @Test(arguments: Kind.allCases)
    func everyVersion_isLaterThanTheOneBefore(kind: Kind) async throws {
        try await with(kind) { setup in
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            let first = try await sent(setup)
            #expect(await setup.lists.rename("Stews") == nil)
            let second = try await sent(setup)
            #expect(second.createdAt > first.createdAt)
            let ahead = NostrClock.now() + 5000
            try setup.world.publishList("", at: ahead)
            await setup.start()
            #expect(await setup.lists.rename("Stews") == nil)
            #expect(try await sent(setup).createdAt == ahead + 1)
            #expect(await setup.delete() == nil)
            #expect(try await sent(setup).createdAt == ahead + 2)
        }
    }

    // MARK: - Another device was first

    @Test(arguments: Kind.allCases)
    func anotherDevicesVersion_isNotReplaced_andTheMemberIsTold(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            _ = try await sent(setup)
            // Newer than what the change was made from, and older than the change.
            try setup.world.publishList(try setup.world.encrypt("[[\"\(kind.tag)\",\"\(Self.c)\"]]"), at: 1_700_000_100)
            setup.world.accepts = true
            var phone = setup.restarted()
            await phone.start()
            try await setup.world.nothingPublished()
            let theirs = Shown(name: "Soups", open: [Self.a], hidden: [Self.c])
            #expect(phone.lists.shown == theirs)
            #expect(phone.changes.overruled?.name == "Soups" && phone.changes.overruled?.isDeleted == false)
            #expect(!phone.changes.isWaiting("soups"))

            // Told until it was read, also after a restart. Then never again.
            phone = setup.restarted()
            await phone.start()
            #expect(phone.lists.shown == theirs && phone.changes.overruled?.dTag == "soups")
            phone.changes.overruledWasRead("soups")
            #expect(phone.changes.overruled == nil)
            phone = setup.restarted()
            await phone.start()
            #expect(phone.changes.overruled == nil)
            #expect(await phone.lists.rename("Stews") == nil)
            #expect(try setup.world.decrypt(try await sent(setup).content).contains(Self.c))
        }
    }

    /// A second change after one that didn't arrive looks first, too.
    @Test(arguments: Kind.allCases)
    func anotherChange_afterOneThatWaits_isNotSentOverAnotherDevices(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            _ = try await sent(setup)
            setup.world.accepts = true
            try setup.world.publishList("", at: 1_700_000_100)
            #expect(await setup.lists.rename("Stews") == nil)
            #expect(await eventually { setup.changes.overruled != nil })
            try await setup.world.nothingPublished()
            #expect(setup.lists.shown == soups)
        }
    }

    @Test(arguments: Kind.allCases)
    func aNewList_givesWayToOneWithItsNameFromAnotherDevice(kind: Kind) async throws {
        try await with(kind, isEmpty: true) { setup in
            setup.world.accepts = false
            #expect(await setup.create("Soups") == nil)
            _ = try await sent(setup)
            try setup.world.publishList("", at: 1_700_000_100)
            await setup.sendAgain()
            try await setup.world.nothingPublished()
            #expect(setup.lists.shown == soups && setup.changes.overruled?.name == "Soups")
        }
    }

    /// A relay took it, and its answer got lost. Nothing went wrong, so nothing is said.
    @Test(arguments: Kind.allCases)
    func ourOwnVersion_isRecognised(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            setup.world.keepsWhatItGets = true
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            _ = try await sent(setup)
            let phone = setup.restarted()
            await phone.start()
            try await setup.world.nothingPublished()
            #expect(!phone.changes.isWaiting("soups") && phone.changes.overruled == nil)

            // The first of two arrived, the second didn't.
            #expect(await phone.lists.rename("Stews") == nil)
            _ = try await sent(setup)
            setup.world.keepsWhatItGets = false
            #expect(await phone.lists.remove(Self.a) == nil)
            let second = try await sent(setup)
            setup.world.accepts = true
            await phone.sendAgain()
            #expect(try await sent(setup).id == second.id)
            #expect(phone.changes.overruled == nil)
            #expect(phone.lists.shown == Shown(name: "Stews", open: [Self.b], hidden: []))
        }
    }

    /// Another change is made while the first is still on its way, and only then does the first
    /// one arrive. From there on, another device's version counts from that one.
    @Test(arguments: Kind.allCases)
    func aChangeMadeWhileOneIsOnItsWay_startsFromThatOne(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.world.keepsWhatItGets = true
            setup.world.beforeAnswer = {
                #expect(await setup.lists.rename("Stews") == nil)
                setup.world.accepts = false
                setup.world.keepsWhatItGets = false
            }
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            // The second goes out right after the first, and may be tried twice.
            #expect(await eventually { setup.world.sent.count >= 2 })
            try await Task.sleep(for: .milliseconds(50))
            let first = try #require(setup.world.sent.first), second = try #require(setup.world.sent.last)
            #expect(first.id != second.id && setup.world.sent.dropFirst().allSatisfy { $0.id == second.id })
            setup.world.sent = []
            setup.world.accepts = true
            await setup.sendAgain()
            #expect(try await sent(setup).id == second.id)
            #expect(setup.changes.overruled == nil && !setup.changes.isWaiting("soups"))
        }
    }

    // MARK: - Relays that don't answer

    /// Theirs was seen at the start, and then no relay answered. The phone keeps showing its own
    /// version until the two were compared.
    @Test(arguments: Kind.allCases)
    func aVersionSeenAtTheStart_isComparedFirst(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            _ = try await sent(setup)
            let mine = setup.lists.shown
            try setup.world.publishList("", at: NostrClock.now() + 5000)
            let theirs = setup.world.events
            setup.world.beforeFound = {
                setup.world.events = []
                setup.world.anyAnswer = false
            }
            await setup.start()
            #expect(setup.lists.shown == mine && setup.changes.isWaiting("soups"))
            setup.world.events = theirs
            setup.world.anyAnswer = true
            await setup.sendAgain()
            try await setup.world.nothingPublished()
            #expect(setup.lists.shown == soups && setup.changes.overruled != nil)
        }
    }

    @Test(arguments: Kind.allCases)
    func oneAnswerIsEnough_andWithoutAnyItWaits(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            _ = try await sent(setup)
            setup.world.accepts = true
            setup.world.allAnswer = false
            setup.world.anyAnswer = false
            await setup.sendAgain()
            try await setup.world.nothingPublished()
            #expect(setup.changes.isWaiting("soups"))
            setup.world.anyAnswer = true
            await setup.sendAgain()
            _ = try await sent(setup)
            #expect(!setup.changes.isWaiting("soups"))
        }
    }

    /// Theirs is newer, and the signer app hasn't opened it yet.
    @Test(arguments: Kind.allCases)
    func aVersionThatCantBeReadYet_keepsBothFromBeingLost(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            _ = try await sent(setup)
            setup.world.accepts = true
            setup.signer.set(answers: false)
            try setup.world.publishList(try setup.world.encrypt("[[\"\(kind.tag)\",\"\(Self.c)\"]]"), at: 1_700_000_100)
            let phone = setup.restarted()
            await phone.start()
            #expect(phone.changes.isWaiting("soups") && phone.changes.overruled == nil)
            #expect(await phone.lists.rename("Stews") == .notChecked)
            try await setup.world.nothingPublished()
            setup.signer.set(answers: true)
            await phone.sendAgain()
            try await setup.world.nothingPublished()
            #expect(phone.lists.shown == Shown(name: "Soups", open: [Self.a], hidden: [Self.c]))
            #expect(phone.changes.overruled != nil)
        }
    }

    /// Theirs was seen and couldn't be opened, and then no relay had it any more. Ours took its
    /// place, so the list can be changed again.
    @Test(arguments: Kind.allCases, [false, true])
    func aVersionThatWentAway_doesNotLockTheList(kind: Kind, savedByAnEarlierRun: Bool) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            _ = try await sent(setup)
            setup.world.accepts = true
            setup.signer.set(answers: false)
            try setup.world.publishList(try setup.world.encrypt("[[\"\(kind.tag)\",\"\(Self.c)\"]]"), at: 1_700_000_100)
            var phone = setup.restarted()
            await phone.start()
            #expect(await phone.lists.rename("Stews") == .notChecked)
            setup.signer.set(answers: true)
            setup.world.events = []
            if savedByAnEarlierRun {
                // It arrived while another account was open.
                let other = try World(kind)
                defer { other.cleanUp() }
                setup.world.beforeAnswer = {
                    if kind == .notes { await phone.lists.notes.bootstrap(keypair: other.keypair) } else { await phone.lists.people.bootstrap(keypair: other.keypair) }
                }
            }
            await phone.sendAgain()
            _ = try await sent(setup)
            if savedByAnEarlierRun {
                phone = setup.restarted()
                await phone.start()
            }
            #expect(await phone.lists.rename("Stews") == nil)
            #expect(try await sent(setup).tags.contains(["title", "Stews"]))
        }
    }

    // MARK: - Deleting

    @Test(arguments: Kind.allCases)
    func aDeletedList_staysDeleted(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            #expect(await setup.delete() == nil)
            let removal = try await sent(setup)
            #expect(removal.tags == [["d", "soups"]] && removal.content.isEmpty)
            #expect(setup.lists.shown == nil)

            // Sent again, the same one, and a relay that still has the list doesn't bring it back.
            var phone = setup.restarted()
            await phone.start()
            #expect(phone.lists.shown == nil)
            #expect(try await sent(setup).id == removal.id)
            setup.world.accepts = true
            await phone.sendAgain()
            #expect(try await sent(setup).id == removal.id)

            // Also once the deletion has arrived: one relay may have missed it, another has it.
            for events in [setup.world.events, [removal]] {
                setup.world.events = events
                phone = setup.restarted()
                await phone.start()
                #expect(phone.lists.shown == nil)
            }
            try await setup.world.nothingPublished()

            // A new list with its name comes after the deletion.
            #expect(await phone.lists.create("Soups") == "soups")
            #expect(try await sent(setup).createdAt > removal.createdAt)
            phone = setup.restarted()
            await phone.start()
            #expect(phone.lists.shown == Shown(name: "Soups", open: [], hidden: []))

            // Somebody made it again elsewhere.
            #expect(await phone.delete() == nil)
            let second = try await sent(setup)
            try setup.world.publishList("", at: second.createdAt + 100)
            await phone.start()
            #expect(phone.lists.shown == soups && phone.changes.overruled == nil)
        }
    }

    /// Its first try fails. A relay has the deletion, or missed it and still has the old list.
    @Test(arguments: Kind.allCases, [false, true])
    func aNewListAfterADeletion_isNotTakenForAnotherDevices(kind: Kind, isMissed: Bool) async throws {
        try await with(kind) { setup in
            #expect(await setup.delete() == nil)
            let removal = try await sent(setup)
            if !isMissed { setup.world.events = [removal] }
            setup.world.accepts = false
            #expect(await setup.create("Soups") == nil)
            _ = try await sent(setup)
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            _ = try await sent(setup)
            setup.world.accepts = true
            let phone = setup.restarted()
            await phone.start()
            #expect(setup.world.entries(try await sent(setup)) == [Self.b])
            #expect(phone.lists.shown == Shown(name: "Soups", open: [Self.b], hidden: []))
            #expect(phone.changes.overruled == nil)
        }
    }

    /// Untitled, and with entries this app doesn't show.
    @Test(arguments: Kind.allCases, [["a", "30023:x:soup"], ["t", "soup"], ["description", "soup"]])
    func anotherAppsList_isNotADeletion(kind: Kind, tag: [String]) async throws {
        try await with(kind) { setup in
            setup.world.events = [try NostrEvent.sign(
                privkey32: setup.world.privkey, pubkey: setup.keypair.pubkey, kind: kind.number, createdAt: 1_700_000_100,
                tags: [["d", "soups"], tag], content: "")]
            await setup.start()
            #expect(setup.lists.shown != nil && setup.changes.removedAt("soups") == nil)
        }
    }

    @Test(arguments: Kind.allCases)
    func aDeletion_givesWayToAChangeFromAnotherDevice(kind: Kind) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            #expect(await setup.delete() == nil)
            _ = try await sent(setup)
            setup.world.accepts = true
            try setup.world.publishList("", at: 1_700_000_100)
            let phone = setup.restarted()
            await phone.start()
            try await setup.world.nothingPublished()
            #expect(phone.lists.shown == soups && phone.changes.overruled?.name == "Soups")
            #expect(phone.changes.overruled?.isDeleted == false, "the list is there")
        }
    }

    /// Another device changed the list, and the member deletes it here before reading that. It
    /// wasn't deleted on another device. `isSigning`: the news comes while the deletion is being signed.
    @Test(arguments: Kind.allCases, [false, true])
    func theOwnDeletion_isNotToldAsAnotherDevices(kind: Kind, isSigning: Bool) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            _ = try await sent(setup)
            let phone = setup.restarted()
            var deletion: Task<ListEditRefusal?, Never>?
            if isSigning {
                await phone.start()
                setup.world.sent = []
                setup.signer.waitToSign()
                let before = setup.signer.signatures
                deletion = Task { await phone.delete() }
                #expect(await eventually { setup.signer.signatures == before + 1 })
            }
            try setup.world.publishList("", at: 1_700_000_100)
            setup.world.accepts = true
            await phone.start()
            if isSigning { await phone.sendAgain() }
            #expect(phone.changes.overruled?.isDeleted == false)
            if let deletion {
                setup.signer.signNow()
                try await Task.sleep(for: .milliseconds(50))
                setup.signer.signFromNowOn()
                #expect(await deletion.value == nil)
            } else {
                #expect(await phone.delete() == nil)
            }
            _ = try await sent(setup)
            for one in [phone, setup.restarted()] {
                await one.start()
                #expect(one.lists.shown == nil && one.changes.overruled == nil)
            }
        }
    }

    /// Both wanted the same, so there is nothing to tell. `isEditedFirst`: another change, not sent either, came before it.
    @Test(arguments: Kind.allCases, [false, true])
    func aDeletionHereAndOnAnotherDevice_isDone(kind: Kind, isEditedFirst: Bool) async throws {
        try await with(kind) { setup in
            setup.world.accepts = false
            if isEditedFirst {
                #expect(await setup.lists.add(Self.b, hidden: false) == nil)
                _ = try await sent(setup)
            }
            #expect(await setup.delete() == nil)
            _ = try await sent(setup)
            setup.world.accepts = true
            setup.world.events = [try NostrEvent.sign(
                privkey32: setup.world.privkey, pubkey: setup.keypair.pubkey, kind: kind.number, createdAt: 1_700_000_100,
                tags: [["d", "soups"]], content: "")]
            #expect(setup.changes.hasWaiting("soups"))
            for phone in [setup.restarted(), setup.restarted()] {
                await phone.start()
                #expect(phone.lists.shown == nil && phone.changes.waitingTags.isEmpty)
                #expect(phone.changes.overruled == nil)
            }
            try await setup.world.nothingPublished()
        }
    }

    /// Deleted on another device: gone here too, not an empty list named after its tag.
    @Test(arguments: Kind.allCases, [false, true])
    func aDeletionFromAnotherDevice_countsHere(kind: Kind, isChangedHere: Bool) async throws {
        try await with(kind) { setup in
            if isChangedHere {
                setup.world.accepts = false
                #expect(await setup.lists.add(Self.b, hidden: false) == nil)
                _ = try await sent(setup)
                setup.world.accepts = true
            }
            setup.world.events = [try NostrEvent.sign(
                privkey32: setup.world.privkey, pubkey: setup.keypair.pubkey, kind: kind.number, createdAt: 1_700_000_100,
                tags: [["d", "soups"]], content: "")]
            for phone in [setup, setup.restarted()] {
                await phone.start()
                #expect(phone.lists.shown == nil)
                #expect(phone.changes.overruled?.isDeleted == (isChangedHere ? true : nil))
            }
            // A relay that missed the deletion doesn't bring it back.
            try setup.world.publishList("")
            let phone = setup.restarted()
            await phone.start()
            #expect(phone.lists.shown == nil)
            try await setup.world.nothingPublished()
        }
    }

    // MARK: - Logout and other accounts

    @Test(arguments: Kind.allCases)
    func aLogout_removesWhatWaits(kind: Kind) async throws {
        try await with(kind) { setup in
            let world = setup.world, pubkey = setup.keypair.pubkey
            func stored() -> [String] { UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasSuffix(pubkey) } }
            world.accepts = false
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            _ = try await sent(setup)
            world.accepts = true

            // The next change waits for its signature, and one more for a relay's answer.
            setup.signer.waitToSign()
            let change = Task { await setup.lists.rename("Stews") }
            #expect(await eventually { setup.signer.signatures == 2 })
            world.isLoggedIn = false
            AccountDeletion.sweepDefaults(pubkey: pubkey)
            #expect(stored().isEmpty)
            setup.signer.signFromNowOn()
            #expect(await change.value != nil)
            await setup.sendAgain()
            try await world.nothingPublished()
            #expect(stored().isEmpty)

            // The same member again, in the same run of the app.
            world.isLoggedIn = true
            await setup.start()
            #expect(setup.lists.shown == soups)
            world.beforeAnswer = {
                world.isLoggedIn = false
                AccountDeletion.sweepDefaults(pubkey: pubkey)
            }
            #expect(await setup.lists.rename("Stews") == nil)
            _ = try await sent(setup)
            #expect(stored().isEmpty)
        }
    }

    /// The lists are still being asked for when the member logs out.
    @Test(arguments: Kind.allCases, [false, true])
    func anAnswerAfterALogout_savesNothing(kind: Kind, isDeleted: Bool) async throws {
        try await with(kind) { setup in
            let world = setup.world, pubkey = setup.keypair.pubkey
            if isDeleted {
                world.events = [try NostrEvent.sign(
                    privkey32: world.privkey, pubkey: pubkey, kind: kind.number, createdAt: 1_700_000_100, tags: [["d", "soups"]], content: "")]
            } else {
                try world.publishList("", at: 1_700_000_100)
            }
            world.beforeFound = {
                world.isLoggedIn = false
                AccountDeletion.sweepDefaults(pubkey: pubkey)
            }
            await setup.start()
            #expect(UserDefaults.standard.dictionaryRepresentation().keys.filter { $0.hasSuffix(pubkey) }.isEmpty)
        }
    }

    /// Both have a list with this tag. One's is being signed, or on its way, when the other changes theirs.
    @Test(arguments: Kind.allCases, [false, true])
    func anotherAccountsList_doesNotWait(kind: Kind, isOnItsWay: Bool) async throws {
        try await with(kind) { setup in
            let other = try World(kind), lists = setup.lists
            defer { other.cleanUp() }
            try other.publishList("")
            setup.world.events += other.events
            var theirs: ListEditRefusal??
            @MainActor func changeTheirs() async {
                if kind == .notes {
                    await lists.notes.bootstrap(keypair: other.keypair)
                    #expect(!setup.changes.isChanging("soups"))
                    theirs = await lists.notes.renameList(dTag: "soups", newName: "Cakes", keypair: other.keypair)
                } else {
                    await lists.people.bootstrap(keypair: other.keypair)
                    #expect(!setup.changes.isChanging("soups"))
                    theirs = await lists.people.renameList(dTag: "soups", newName: "Cakes", keypair: other.keypair)
                }
                #expect(theirs == .some(nil))
                #expect(await eventually { setup.world.sent.contains { $0.pubkey == other.keypair.pubkey } })
            }
            if isOnItsWay {
                setup.world.beforeAnswer = { await changeTheirs() }
                #expect(await lists.rename("Stews") == nil)
                #expect(await eventually { setup.world.sent.count == 2 })
            } else {
                setup.signer.waitToSign()
                let mine = Task { await lists.rename("Stews") }
                #expect(await eventually { setup.signer.signatures == 1 })
                let other = Task { await changeTheirs() }
                #expect(await eventually { theirs == .some(nil) }, "not only once mine is signed")
                setup.signer.signFromNowOn()
                await other.value
                #expect(await mine.value == .notChecked, "the account isn't open any more")
            }
        }
    }

    @Test(arguments: Kind.allCases)
    func anotherAccount_neverSendsIt(kind: Kind) async throws {
        try await with(kind) { setup in
            let other = try World(kind)
            defer { other.cleanUp() }
            func open(_ account: Keypair) async {
                if kind == .notes { await setup.lists.notes.bootstrap(keypair: account) } else { await setup.lists.people.bootstrap(keypair: account) }
            }
            setup.world.accepts = false
            #expect(await setup.lists.add(Self.b, hidden: false) == nil)
            let mine = try await sent(setup)
            await open(other.keypair)
            #expect(setup.lists.shown == nil && !setup.changes.isWaiting("soups"))
            await setup.sendAgain()
            try await setup.world.nothingPublished()

            // Back, and away again while a relay is being asked. Its answer still counts.
            setup.world.accepts = true
            setup.world.beforeAnswer = { await open(other.keypair) }
            await open(setup.keypair)
            #expect(try await sent(setup).id == mine.id)
            await open(setup.keypair)
            try await setup.world.nothingPublished()
            #expect(setup.lists.shown == Shown(name: "Soups", open: [Self.a, Self.b], hidden: []))
        }
    }

    // MARK: - What the member reads

    @Test func eachRefusal_saysWhatDidntHappen() {
        #expect(ListEditRefusal.notSigned(.create).title == "List not created")
        #expect(ListEditRefusal.notSigned(.edit).title == "List not changed")
        #expect(ListEditRefusal.notSigned(.delete).title == "List not deleted")
        #expect(ListEditRefusal.notChecked.title == "List not changed")
        #expect(ListChangesText.overruledTitle("Soups", isDeleted: false) == "\u{201C}Soups\u{201D} changed on another device")
        #expect(ListChangesText.overruledTitle("Soups", isDeleted: true) == "\u{201C}Soups\u{201D} was deleted on another device")
        #expect(ListChangesText.overruled(isDeleted: false).contains("You're now seeing the latest version."))
        #expect(ListChangesText.overruled(isDeleted: true)
            == "Changes you made here weren't saved, because this list was deleted on another device.")
    }
}
