import Foundation
import Testing
@testable import wisp

/// Changing a note list (kind 30003) or a people list (kind 30000) must never lose a private
/// part the app can't read.
@MainActor
@Suite(.serialized)
struct ListPrivatePartTests {

    enum Kind: CaseIterable {
        case notes, people
        var number: Int { self == .notes ? 30003 : 30000 }
        var tag: String { self == .notes ? "e" : "p" }
        var storageKey: String { self == .notes ? "note_lists_" : "people_lists_" }
        var publicKey: String { self == .notes ? "publicNotes" : "publicMembers" }
        var privateKey: String { self == .notes ? "privateNotes" : "privateMembers" }
    }

    /// Text the app can't take entries from.
    enum Unreadable: CaseIterable {
        case otherKey, notAList, oddEntry, plainText, spaces
    }

    /// The same calls for both kinds of list.
    @MainActor
    struct Lists {
        let kind: Kind
        let keypair: Keypair
        let notes: NoteListRepository
        let people: PeopleListRepository

        init(_ kind: Kind, _ keypair: Keypair, _ relays: ListRelays, _ kept: KeptPosts) {
            self.kind = kind
            self.keypair = keypair
            notes = NoteListRepository(relays: relays, kept: kept)
            people = PeopleListRepository(relays: relays)
        }

        func start() async {
            if kind == .notes { await notes.bootstrap(keypair: keypair) } else { await people.bootstrap(keypair: keypair) }
        }
        func add(_ id: String, hidden: Bool, to list: String = "soups") async -> ListEditRefusal? {
            kind == .notes
                ? await notes.addNote(id, to: list, isPrivate: hidden, keypair: keypair)
                : await people.addMember(id, to: list, isPrivate: hidden, keypair: keypair)
        }
        func remove(_ id: String) async -> ListEditRefusal? {
            kind == .notes
                ? await notes.removeNote(id, from: "soups", keypair: keypair)
                : await people.removeMember(id, from: "soups", keypair: keypair)
        }
        func move(_ id: String, hidden: Bool) async -> ListEditRefusal? {
            kind == .notes
                ? await notes.setNotePrivacy(id, in: "soups", isPrivate: hidden, keypair: keypair)
                : await people.setMemberPrivacy(id, in: "soups", isPrivate: hidden, keypair: keypair)
        }
        func rename(_ name: String, list: String = "soups") async -> ListEditRefusal? {
            kind == .notes
                ? await notes.renameList(dTag: list, newName: name, keypair: keypair)
                : await people.renameList(dTag: list, newName: name, keypair: keypair)
        }
        func create(_ name: String) async -> String? {
            kind == .notes
                ? await notes.createList(name: name, keypair: keypair).list?.dTag
                : await people.createList(name: name, keypair: keypair).list?.dTag
        }
        var shown: Shown? {
            if kind == .notes {
                return notes.list(dTag: "soups").map { Shown(name: $0.name, open: $0.publicNotes, hidden: $0.privateNotes) }
            }
            return people.list(dTag: "soups").map { Shown(name: $0.name, open: $0.publicMembers, hidden: $0.privateMembers) }
        }
    }

    struct Shown: Equatable {
        var name: String
        var open: [String]
        var hidden: [String]
    }

    /// The relays, and everything the app publishes to them.
    @MainActor
    final class World {
        let kind: Kind
        let privkey = Schnorr.randomPrivkey()
        let keypair: Keypair
        var events: [NostrEvent] = []
        var sent: [NostrEvent] = []
        var allAnswer = true
        /// Whether one of the relays the lists are published to answers. The others always do.
        var anyAnswer = true
        var accepts = true
        /// A relay keeps what it's sent, whether or not its answer arrives.
        var keepsWhatItGets = false
        var isLoggedIn = true
        var beforeAnswer: (() async -> Void)?
        /// The next time lists are asked for: after they are found, before the app has them.
        var beforeFound: (() async -> Void)?
        var fullChecks = 0
        private var restore: [() -> Void] = []

        init(_ kind: Kind) throws {
            self.kind = kind
            keypair = Keypair(privkey: Hex.encode(privkey), pubkey: Hex.encode(try Schnorr.xonlyPubkey(privkey32: privkey)))
        }

        var relays: ListRelays {
            ListRelays(
                fetch: { relays, filter, waitForAll in
                    if waitForAll { self.fullChecks += 1 }
                    let found = self.events.filter { event in
                        filter.kinds?.contains(event.kind) == true && filter.authors?.contains(event.pubkey) == true
                            && (filter.dTags.map { $0.contains(event.tags.first { $0.first == "d" }?[1] ?? "") } ?? true)
                    }
                    if let wait = self.beforeFound { self.beforeFound = nil; await wait() }
                    return (found, waitForAll && self.allAnswer, self.anyAnswer || relays == RelayDefaults.indexers)
                },
                publish: { event, _ in
                    self.sent.append(event)
                    if self.keepsWhatItGets {
                        self.events.removeAll { ListChanges.dTag(of: $0) == ListChanges.dTag(of: event) && $0.createdAt < event.createdAt }
                        self.events.append(event)
                    }
                    let accepts = self.accepts
                    if let wait = self.beforeAnswer { self.beforeAnswer = nil; await wait() }
                    return accepts
                },
                isLoggedIn: { _ in self.isLoggedIn }
            )
        }

        func open(as keypair: Keypair? = nil, kept: KeptPosts = KeptPosts()) -> Lists { Lists(kind, keypair ?? self.keypair, relays, kept) }

        func encrypt(_ text: String, with key: Data? = nil) throws -> String {
            let convo = try Nip44.getConversationKey(
                privkey32: key ?? privkey, peerXonlyPubkey32: try Schnorr.xonlyPubkey(privkey32: key ?? privkey))
            return try Nip44.encrypt(plaintext: text, conversationKey: convo)
        }

        func decrypt(_ text: String) throws -> String {
            guard !text.isEmpty else { return "" }
            let convo = try Nip44.getConversationKey(
                privkey32: privkey, peerXonlyPubkey32: try Schnorr.xonlyPubkey(privkey32: privkey))
            return try Nip44.decrypt(payload: text, conversationKey: convo)
        }

        func text(_ what: Unreadable) throws -> String {
            switch what {
            case .otherKey: try encrypt("[[\"\(kind.tag)\",\"\(ListPrivatePartTests.c)\"]]", with: Schnorr.randomPrivkey())
            case .notAList: try encrypt("{\"soup\":1}")
            case .oddEntry: try encrypt("[[\"\(kind.tag)\",\"\(ListPrivatePartTests.c)\"],\"soup\"]")
            case .plainText: "my favourite soups"
            case .spaces: " "
            }
        }

        /// Puts the list "soups", with a public `a`, on the relays, as the only one.
        @discardableResult
        func publishList(_ content: String, at time: Int = 1_700_000_000) throws -> NostrEvent {
            let event = try version(of: "soups", content, at: time)
            events = [event]
            return event
        }

        func version(of list: String, _ content: String, at time: Int) throws -> NostrEvent {
            try NostrEvent.sign(
                privkey32: privkey, pubkey: keypair.pubkey, kind: kind.number, createdAt: time,
                tags: [["d", list], ["title", "Soups"], [kind.tag, ListPrivatePartTests.a]], content: content)
        }

        /// What an app version from before this fix left on the phone.
        func saveOldCopy(open: [String] = [ListPrivatePartTests.a], hidden: [String] = [], at time: Int = 1_700_000_000) throws {
            let copy: [String: Any] = [
                "pubkey": keypair.pubkey, "dTag": "soups", "name": "Soups",
                kind.publicKey: open, kind.privateKey: hidden, "createdAt": time,
            ]
            UserDefaults.standard.set(try JSONSerialization.data(withJSONObject: [copy]), forKey: kind.storageKey + keypair.pubkey)
        }

        /// The account, with its key in a signer app instead of on the phone.
        func remote(_ signer: any RemoteSigning) -> Keypair {
            let key = "nip46_account_pubkeys", defaults = UserDefaults.standard, pubkey = keypair.pubkey
            defaults.set((defaults.stringArray(forKey: key) ?? []) + [pubkey], forKey: key)
            Signer.remoteSigningOverrides[pubkey] = signer
            restore.append {
                Signer.remoteSigningOverrides[pubkey] = nil
                let rest = (defaults.stringArray(forKey: key) ?? []).filter { $0 != pubkey }
                if rest.isEmpty { defaults.removeObject(forKey: key) } else { defaults.set(rest, forKey: key) }
            }
            return Keypair(privkey: "", pubkey: pubkey)
        }

        func cleanUp() {
            restore.forEach { $0() }
            UserDefaults.standard.removeObject(forKey: kind.storageKey + keypair.pubkey)
            UserDefaults.standard.removeObject(forKey: kind.storageKey + "unread_" + keypair.pubkey)
            UserDefaults.standard.removeObject(forKey: kind.storageKey + "changes_" + keypair.pubkey)
        }

        /// The only event published since the last call. Publishing goes on after the edit returns.
        func published(_ here: SourceLocation = #_sourceLocation) async throws -> NostrEvent {
            for _ in 0..<200 where sent.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
            #expect(sent.count == 1, sourceLocation: here)
            let event = try #require(sent.last, sourceLocation: here)
            sent = []
            return event
        }

        func nothingPublished(_ here: SourceLocation = #_sourceLocation) async throws {
            try await Task.sleep(for: .milliseconds(100))
            #expect(sent.isEmpty, sourceLocation: here)
        }

        func entries(_ event: NostrEvent) -> [String] {
            event.tags.filter { $0.first == kind.tag }.map { $0[1] }
        }
    }

    typealias FakeSigner = ListSigner

    nonisolated static let a = String(repeating: "a1", count: 32)
    nonisolated static let b = String(repeating: "b2", count: 32)
    nonisolated static let c = String(repeating: "c3", count: 32)

    // MARK: - A private part the app can't read

    @Test(arguments: Kind.allCases, Unreadable.allCases)
    func editsThatDontNeedThePrivatePartKeepItsText(kind: Kind, what: Unreadable) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let text = try world.text(what)
        try world.publishList(text)
        let lists = world.open()
        await lists.start()
        #expect(lists.shown == Shown(name: "Soups", open: [Self.a], hidden: []))

        #expect(await lists.add(Self.b, hidden: false) == nil)
        var event = try await world.published()
        #expect(event.content == text)
        #expect(world.entries(event) == [Self.a, Self.b])

        #expect(await lists.remove(Self.a) == nil)
        event = try await world.published()
        #expect(event.content == text)
        #expect(world.entries(event) == [Self.b])

        #expect(await lists.rename("Stews") == nil)
        event = try await world.published()
        #expect(event.content == text)
        #expect(event.tags.contains(["title", "Stews"]))
        #expect(lists.shown == Shown(name: "Stews", open: [Self.b], hidden: []))
    }

    @Test(arguments: Kind.allCases, Unreadable.allCases)
    func editsThatNeedThePrivatePartAreRefused(kind: Kind, what: Unreadable) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        try world.publishList(try world.text(what))
        let lists = world.open()
        await lists.start()

        #expect(await lists.add(Self.b, hidden: true) == .privatePartUnreadable)
        #expect(await lists.add(Self.a, hidden: true) == .privatePartUnreadable)
        #expect(await lists.move(Self.a, hidden: true) == .privatePartUnreadable)
        try await world.nothingPublished()
        #expect(lists.shown == Shown(name: "Soups", open: [Self.a], hidden: []))

        // The same after a restart: nothing of the refused changes was saved.
        let again = world.open()
        await again.start()
        #expect(again.shown == Shown(name: "Soups", open: [Self.a], hidden: []))
    }

    @Test(arguments: Kind.allCases)
    func theTextIsStillKeptAfterARestartWithoutAConnection(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let text = try world.text(.otherKey)
        try world.publishList(text)
        await world.open().start()

        world.events = []
        world.allAnswer = false
        let lists = world.open()
        await lists.start()
        #expect(await lists.add(Self.b, hidden: true) == .privatePartUnreadable)
        #expect(await lists.add(Self.b, hidden: false) == nil)
        #expect(try await world.published().content == text)
    }

    @Test(arguments: Kind.allCases)
    func aNewerReadableVersionCanBeChangedAgain(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        try world.publishList(try world.text(.otherKey))
        let lists = world.open()
        await lists.start()
        try world.publishList(try world.encrypt("[[\"\(kind.tag)\",\"\(Self.c)\"]]"), at: 1_700_000_100)
        await lists.start()
        #expect(lists.shown?.hidden == [Self.c])
        #expect(await lists.add(Self.b, hidden: true) == nil)
        let json = try world.decrypt(try await world.published().content)
        #expect(json == "[[\"\(kind.tag)\",\"\(Self.c)\"],[\"\(kind.tag)\",\"\(Self.b)\"]]")
    }

    /// First opened without a key, then with it.
    @Test(arguments: Kind.allCases)
    func thePrivatePartIsReadOnceTheAccountHasItsKey(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        try world.publishList(try world.encrypt("[[\"\(kind.tag)\",\"\(Self.c)\"]]"))
        let watching = world.open(as: Keypair(privkey: "", pubkey: world.keypair.pubkey))
        await watching.start()
        #expect(watching.shown?.hidden == [])

        let lists = world.open()
        await lists.start()
        #expect(lists.shown?.hidden == [Self.c])
        #expect(await lists.add(Self.b, hidden: true) == nil)
        #expect(try world.decrypt(try await world.published().content).contains(Self.c))
    }

    // MARK: - Which posts stay on this phone

    /// While a list can't be read, any post may be in it, so all of them count as kept.
    private func isKept(_ id: String, _ kept: KeptPosts) -> Bool? {
        kept.has(NostrEvent(id: id, pubkey: Self.b, kind: 1, createdAt: 1, tags: [], content: "", sig: ""))
    }

    @Test(arguments: Unreadable.allCases)
    func withAListThatCantBeRead_everyPostCountsAsKept(what: Unreadable) async throws {
        let world = try World(.notes)
        defer { world.cleanUp() }
        try world.publishList(try world.text(what))
        var kept = KeptPosts()
        var lists = world.open(kept: kept)
        await lists.start()
        #expect(isKept(Self.a, kept) == true && isKept(Self.c, kept) == true)

        // Opened again without a connection.
        world.events = []
        kept = KeptPosts()
        lists = world.open(kept: kept)
        await lists.start()
        #expect(isKept(Self.c, kept) == true)

        await lists.notes.deleteList(dTag: "soups", keypair: world.keypair)
        #expect(isKept(Self.c, kept) == false)
    }

    /// An empty private part was read, also one that another app encrypted.
    @Test(arguments: ["", "[]", "entries"])
    func withAListThatWasRead_onlyItsPostsCountAsKept(what: String) async throws {
        let world = try World(.notes)
        defer { world.cleanUp() }
        let json = what == "entries" ? "[[\"e\",\"\(Self.c)\"]]" : what
        try world.publishList(json.isEmpty ? "" : try world.encrypt(json))
        let kept = KeptPosts()
        await world.open(kept: kept).start()
        #expect(isKept(Self.a, kept) == true)
        #expect(isKept(Self.b, kept) == false)
        #expect(isKept(Self.c, kept) == (what == "entries"))
    }

    @Test func whileASignerAppIsSilent_everyPostCountsAsKept() async throws {
        let world = try World(.notes)
        defer { world.cleanUp() }
        let signer = FakeSigner(privkey: world.privkey, pubkey: world.keypair.pubkey)
        try world.publishList(try world.encrypt("[[\"e\",\"\(Self.c)\"]]"))
        await signer.set(answers: false)
        let kept = KeptPosts(), lists = world.open(as: world.remote(signer), kept: kept)
        await lists.start()
        #expect(lists.shown == nil && isKept(Self.b, kept) == true)
        await signer.set(answers: true)
        await lists.start()
        #expect(isKept(Self.b, kept) == false && isKept(Self.c, kept) == true)
    }

    // MARK: - A private part the app can read

    @Test(arguments: Kind.allCases, ["", "[]", "entries"])
    func aReadableListTakesEveryEdit(kind: Kind, what: String) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let hidden = what == "entries" ? [Self.c] : []
        let json = what == "entries" ? "[[\"\(kind.tag)\",\"\(Self.c)\"]]" : what
        try world.publishList(json.isEmpty ? "" : try world.encrypt(json))
        let lists = world.open()
        await lists.start()
        #expect(lists.shown == Shown(name: "Soups", open: [Self.a], hidden: hidden))

        func privateEntries() async throws -> [String] {
            let text = try world.decrypt(try await world.published().content)
            guard !text.isEmpty else { return [] }
            let tags = try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [[String]]
            return try #require(tags).map { $0[1] }
        }
        #expect(await lists.add(Self.b, hidden: true) == nil)
        #expect(try await privateEntries() == hidden + [Self.b])
        #expect(await lists.move(Self.a, hidden: true) == nil)
        #expect(try await privateEntries() == hidden + [Self.b, Self.a])
        #expect(await lists.move(Self.a, hidden: false) == nil)
        #expect(try await privateEntries() == hidden + [Self.b])
        #expect(await lists.rename("Stews") == nil)
        #expect(try await privateEntries() == hidden + [Self.b])
        #expect(await lists.remove(Self.b) == nil)
        #expect(try await privateEntries() == hidden)
        #expect(lists.shown == Shown(name: "Stews", open: [Self.a], hidden: hidden))
        #expect(world.fullChecks == 0, "a list the app has read isn't checked again")
    }

    @Test(arguments: Kind.allCases)
    func aListMadeHereNeedsNoCheck(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        world.allAnswer = false
        let lists = world.open()
        await lists.start()
        let list = try #require(await lists.create("Soups"))
        _ = try await world.published()
        #expect(await lists.add(Self.b, hidden: true, to: list) == nil)
        #expect(try world.decrypt(try await world.published().content).contains(Self.b))
        #expect(world.fullChecks == 0)
    }

    @Test(arguments: Kind.allCases)
    func anEditWithNothingToChangeDoesNothing(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        try world.publishList(try world.text(.otherKey))
        let lists = world.open()
        await lists.start()
        #expect(await lists.remove(Self.b) == nil)
        #expect(await lists.move(Self.a, hidden: false) == nil)
        #expect(await lists.add("soup", hidden: true) == nil)
        #expect(await lists.rename("  ") == nil)
        try await world.nothingPublished()
    }

    // MARK: - Copies saved before this fix

    /// The saved copy has the published version's date, but not its private part.
    @Test(arguments: Kind.allCases)
    func anOldCopyIsReadAgainAtTheStart(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let text = try world.text(.otherKey)
        try world.saveOldCopy()
        try world.publishList(text)
        let lists = world.open()
        await lists.start()
        #expect(await lists.add(Self.b, hidden: true) == .privatePartUnreadable)
        #expect(await lists.add(Self.b, hidden: false) == nil)
        #expect(try await world.published().content == text)
        #expect(world.fullChecks == 0)
    }

    /// The start didn't find the list. The first change looks for it on every relay.
    @Test(arguments: Kind.allCases)
    func theFirstEditOfAnOldCopyStartsFromThePublishedList(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let text = try world.text(.notAList)
        try world.saveOldCopy()
        let lists = world.open()
        await lists.start()
        try world.publishList(text)
        world.allAnswer = false
        #expect(await lists.add(Self.b, hidden: true) == .privatePartUnreadable)
        #expect(await lists.rename("Stews") == nil)
        let event = try await world.published()
        #expect(event.content == text)
        #expect(event.tags.contains(["title", "Stews"]))
        #expect(world.fullChecks == 1, "once the list is known, it isn't checked again")
    }

    @Test(arguments: Kind.allCases)
    func anOldCopyThatCantBeCheckedIsntChanged(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        try world.saveOldCopy()
        world.allAnswer = false
        let lists = world.open()
        await lists.start()
        #expect(await lists.add(Self.b, hidden: false) == .notChecked)
        #expect(await lists.remove(Self.a) == .notChecked)
        #expect(await lists.rename("Stews") == .notChecked)
        #expect(await lists.move(Self.a, hidden: true) == .notChecked)
        try await world.nothingPublished()
        #expect(lists.shown == Shown(name: "Soups", open: [Self.a], hidden: []))

        world.allAnswer = true
        #expect(await lists.add(Self.b, hidden: true) == nil, "no relay has the list, so there is nothing to lose")
        #expect(try world.decrypt(try await world.published().content).contains(Self.b))
    }

    /// The last change on this phone never reached the relays: it stays, and so does the text.
    @Test(arguments: Kind.allCases)
    func anOldCopyNewerThanThePublishedListKeepsBoth(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let text = try world.text(.otherKey)
        try world.saveOldCopy(open: [Self.a, Self.b], at: 1_700_000_500)
        try world.publishList(text)
        let lists = world.open()
        await lists.start()
        world.allAnswer = false
        #expect(await lists.rename("Stews") == .notChecked, "a relay that didn't answer may have a newer one")
        world.allAnswer = true
        #expect(await lists.rename("Stews") == nil)
        let event = try await world.published()
        #expect(event.content == text)
        #expect(world.entries(event) == [Self.a, Self.b])
    }

    /// Its private entries are there, so the app could read them.
    @Test(arguments: Kind.allCases)
    func anOldCopyWithPrivateEntriesNeedsNoCheck(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        try world.saveOldCopy(hidden: [Self.c])
        world.allAnswer = false
        let lists = world.open()
        await lists.start()
        #expect(await lists.rename("Stews") == nil)
        #expect(try world.decrypt(try await world.published().content).contains(Self.c))
        #expect(world.fullChecks == 0)
    }

    // MARK: - An account with a signer app

    @Test(arguments: Kind.allCases, Unreadable.allCases.filter { $0 != .otherKey })
    func withASignerAppUnreadableTextIsKeptToo(kind: Kind, what: Unreadable) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let keypair = world.remote(FakeSigner(privkey: world.privkey, pubkey: world.keypair.pubkey))
        let text = try world.text(what)
        try world.publishList(text)
        let lists = world.open(as: keypair)
        await lists.start()
        #expect(await lists.add(Self.b, hidden: true) == .privatePartUnreadable)
        #expect(await lists.add(Self.b, hidden: false) == nil)
        #expect(try await world.published().content == text)
    }

    /// The signer didn't answer for the newest version, and the phone still has the one before.
    @Test(arguments: Kind.allCases)
    func theVersionBeforeIsntChangedWhileTheSignerIsSilent(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let signer = FakeSigner(privkey: world.privkey, pubkey: world.keypair.pubkey)
        let keypair = world.remote(signer)
        try world.publishList("")
        var lists = world.open(as: keypair)
        await lists.start()

        try world.publishList(try world.encrypt("[[\"\(kind.tag)\",\"\(Self.c)\"]]"), at: 1_700_000_100)
        await signer.set(answers: false)
        await lists.start()
        func everyEditIsRefused(_ lists: Lists) async throws {
            #expect(await lists.add(Self.b, hidden: false) == .notChecked)
            #expect(await lists.add(Self.b, hidden: true) == .notChecked)
            #expect(await lists.remove(Self.a) == .notChecked)
            #expect(await lists.rename("Stews") == .notChecked)
            #expect(await lists.move(Self.a, hidden: true) == .notChecked)
            try await world.nothingPublished()
        }
        try await everyEditIsRefused(lists)

        // After a restart that doesn't find the newest version, the app still knows about it.
        let newest = world.events
        world.events = []
        lists = world.open(as: keypair)
        await lists.start()
        try await everyEditIsRefused(lists)

        world.events = newest
        await signer.set(answers: true)
        #expect(await lists.add(Self.b, hidden: false) == nil)
        #expect(try world.decrypt(try await world.published().content).contains(Self.c))
        #expect(lists.shown == Shown(name: "Soups", open: [Self.a, Self.b], hidden: [Self.c]))
    }

    /// The signer app still waits for the member while they edit. It's asked about one list at a
    /// time, so the lists it hasn't been asked about yet count too.
    @Test(arguments: Kind.allCases)
    func nothingOlderIsPublishedWhileTheSignerIsBeingAsked(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let signer = FakeSigner(privkey: world.privkey, pubkey: world.keypair.pubkey)
        let keypair = world.remote(signer)
        world.events = [try world.version(of: "soups", "", at: 1_700_000_000), try world.version(of: "stews", "", at: 1_700_000_000)]
        let lists = world.open(as: keypair)
        await lists.start()

        let text = try world.encrypt("[[\"\(kind.tag)\",\"\(Self.c)\"]]")
        let newest = try ["soups", "stews", "cakes"].map { try world.version(of: $0, text, at: 1_700_000_100) }
        world.events = newest
        await signer.wait()
        let start = Task { await lists.start() }
        for _ in 0..<200 where await signer.asked == 0 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(await signer.asked == 1)

        // The app closes now, and next time no relay has the newest versions.
        world.events = []
        let again = world.open(as: keypair)
        await again.start()
        for list in ["soups", "stews"] { #expect(await again.rename("New", list: list) == .notChecked) }
        #expect(await again.create("Cakes") == "cakes-2")
        #expect(try await world.published().tags.contains(["d", "cakes-2"]))
        world.events = newest

        let soups = Task { await lists.rename("New") }
        let stews = Task { await lists.rename("New", list: "stews") }
        try await world.nothingPublished()
        #expect(await lists.create("Cakes") == "cakes-2")
        #expect(try await world.published().tags.contains(["d", "cakes-2"]))

        await signer.goOn()
        #expect(await soups.value == nil)
        #expect(await stews.value == nil)
        await start.value
        for _ in 0..<200 where world.sent.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        #expect(world.sent.count == 2)
        for event in world.sent {
            #expect(event.tags.contains(["title", "New"]))
            #expect(try world.decrypt(event.content).contains(Self.c))
        }
    }

    /// The check before an edit found the newer version, and the next check doesn't.
    @Test(arguments: Kind.allCases)
    func aNewerVersionFoundByTheCheckIsRemembered(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let signer = FakeSigner(privkey: world.privkey, pubkey: world.keypair.pubkey)
        let keypair = world.remote(signer)
        try world.saveOldCopy()
        let lists = world.open(as: keypair)
        await lists.start()
        await signer.set(answers: false)
        try world.publishList(try world.encrypt("[[\"\(kind.tag)\",\"\(Self.c)\"]]"), at: 1_700_000_100)
        #expect(await lists.rename("Stews") == .notChecked)
        world.events = []
        #expect(await lists.rename("Stews") == .notChecked)
        try await world.nothingPublished()
    }

    /// A version in between can be read. The newest one still can't.
    @Test(arguments: Kind.allCases)
    func readingAVersionInBetweenIsntEnough(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let signer = FakeSigner(privkey: world.privkey, pubkey: world.keypair.pubkey)
        let keypair = world.remote(signer)
        try world.publishList("")
        let lists = world.open(as: keypair)
        await lists.start()
        await signer.set(answers: false)
        let newest = try world.publishList(try world.encrypt("[[\"\(kind.tag)\",\"\(Self.c)\"]]"), at: 1_700_000_200)
        await lists.start()
        try world.publishList("", at: 1_700_000_100)
        await lists.start()
        #expect(await lists.rename("Stews") == .notChecked)
        try await world.nothingPublished()

        world.events = [newest]
        await signer.set(answers: true)
        #expect(await lists.rename("Stews") == nil)
        #expect(try world.decrypt(try await world.published().content).contains(Self.c))
    }

    /// The list isn't shown, but a new one with its name must not take its place.
    @Test(arguments: Kind.allCases)
    func aNewListDoesntReplaceOneTheSignerDidntAnswerFor(kind: Kind) async throws {
        let world = try World(kind)
        defer { world.cleanUp() }
        let signer = FakeSigner(privkey: world.privkey, pubkey: world.keypair.pubkey)
        let keypair = world.remote(signer)
        await signer.set(answers: false)
        try world.publishList(try world.encrypt("[[\"\(kind.tag)\",\"\(Self.c)\"]]"))
        let lists = world.open(as: keypair)
        await lists.start()
        #expect(lists.shown == nil)
        #expect(await lists.create("Soups") == "soups-2")
    }

    // MARK: - Two accounts

    /// The other account's lists are open by the time the check is done.
    @Test(arguments: Kind.allCases, [true, false])
    func aCheckThatEndsAfterAnAccountSwitchChangesNothing(kind: Kind, otherNeedsCheck: Bool) async throws {
        let world = try World(kind), other = try World(kind)
        defer { world.cleanUp(); other.cleanUp() }
        try world.saveOldCopy()
        try other.saveOldCopy(open: [Self.b], hidden: otherNeedsCheck ? [] : [Self.c])
        var switchAccount: (() async -> Void)?
        let relays = ListRelays(
            fetch: { _, _, waitForAll in
                guard waitForAll, let go = switchAccount else { return ([], false, false) }
                switchAccount = nil
                await go()
                return ([], true, true)
            },
            publish: { event, _ in world.sent.append(event); return true }
        )
        let lists = Lists(kind, world.keypair, relays, KeptPosts())
        await lists.start()
        switchAccount = {
            if kind == .notes { await lists.notes.bootstrap(keypair: other.keypair) } else { await lists.people.bootstrap(keypair: other.keypair) }
        }
        #expect(await lists.rename("Stews") == .notChecked)
        #expect(lists.shown == Shown(name: "Soups", open: [Self.b], hidden: otherNeedsCheck ? [] : [Self.c]))
        try await world.nothingPublished()
        guard otherNeedsCheck else { return }

        // The answer was about the first account. The list open now still needs its own check.
        let refusal = kind == .notes
            ? await lists.notes.renameList(dTag: "soups", newName: "Stews", keypair: other.keypair)
            : await lists.people.renameList(dTag: "soups", newName: "Stews", keypair: other.keypair)
        #expect(refusal == .notChecked)
        try await world.nothingPublished()
    }
}

/// A signer app holding the account's key. It can be out of reach, or wait for the member.
@MainActor
final class ListSigner: RemoteSigning {
    struct NoAnswer: Error {}
    let privkey: Data
    let pubkey: String
    var answers = true

    init(privkey: Data, pubkey: String) {
        self.privkey = privkey
        self.pubkey = pubkey
    }
    func set(answers: Bool) { self.answers = answers }

    private(set) var asked = 0
    private var waits = false
    private var waiting: [CheckedContinuation<Void, Never>] = []
    func wait() { waits = true }
    func goOn() {
        waits = false
        waiting.forEach { $0.resume() }
        waiting = []
    }

    /// Asked to sign.
    private(set) var signatures = 0
    private var signs = true
    private var encrypts = true
    private var waitsToSign = false
    func set(signs: Bool = true, encrypts: Bool = true) { self.signs = signs; self.encrypts = encrypts }
    func waitToSign() { waitsToSign = true }
    /// Only the request that is open now.
    func signNow() { waiting.forEach { $0.resume() }; waiting = [] }
    func signFromNowOn() { waitsToSign = false; signNow() }

    @MainActor func signEvent(unsigned: [String: Any]) async throws -> NostrEvent {
        signatures += 1
        if waitsToSign { await withCheckedContinuation { waiting.append($0) } }
        guard signs else { throw NoAnswer() }
        return try NostrEvent.sign(
            privkey32: privkey, pubkey: pubkey, kind: unsigned["kind"] as! Int, createdAt: unsigned["created_at"] as! Int,
            tags: unsigned["tags"] as! [[String]], content: unsigned["content"] as! String)
    }
    @MainActor func nip44Encrypt(peerPubkeyHex: String, plaintext: String) async throws -> String {
        guard encrypts else { throw NoAnswer() }
        return try Nip44.encrypt(plaintext: plaintext, conversationKey: key(peerPubkeyHex))
    }
    @MainActor func nip44Decrypt(peerPubkeyHex: String, ciphertext: String) async throws -> String {
        asked += 1
        if waits { await withCheckedContinuation { waiting.append($0) } }
        guard answers else { throw NoAnswer() }
        return try Nip44.decrypt(payload: ciphertext, conversationKey: key(peerPubkeyHex))
    }
    private func key(_ peer: String) throws -> Data {
        try Nip44.getConversationKey(privkey32: privkey, peerXonlyPubkey32: Hex.decode(peer)!)
    }
}
