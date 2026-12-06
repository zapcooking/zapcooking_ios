import Foundation
import Testing
@testable import wisp

/// Smallest body that passes `RecipeParser.validateMarkdownTemplate`.
/// File-scope, not a static — see `RecipeAuthoredFeedTests`.
private let profileTestRecipeBody = "## Ingredients\n\n- flour\n- water\n\n## Directions\n\n1. Mix.\n2. Bake."

/// Records the author of every authored-feed query, so a test can say whose
/// recipes a refresh asked the relays for. Everything else is the real format.
private final class AuthorQuerySpyFormat: RecipeFormat {
    private let base = Nip23RecipeFormat()
    private(set) var queriedAuthors: [String] = []

    var kind: Int { base.kind }
    var formatRank: Int { base.formatRank }
    func matches(_ event: NostrEvent) -> Bool { base.matches(event) }
    func parse(_ event: NostrEvent) -> RecipeParser.Recipe { base.parse(event) }
    func serialize(
        recipe: RecipeParser.Recipe, title: String, imageUrls: [String], categories: [String]
    ) -> UnsignedRecipeEvent {
        base.serialize(recipe: recipe, title: title, imageUrls: imageUrls, categories: categories)
    }
    func serializeEdit(
        recipe: RecipeParser.Recipe, title: String, imageUrls: [String], categories: [String],
        original: NostrEvent
    ) -> UnsignedRecipeEvent {
        base.serializeEdit(
            recipe: recipe, title: title, imageUrls: imageUrls, categories: categories, original: original
        )
    }
    func slug(_ title: String) -> String { base.slug(title) }
    func feedFilter(limit: Int, until: Int?) -> NostrFilter { base.feedFilter(limit: limit, until: until) }
    func authorFeedFilter(author: String, limit: Int, until: Int?) -> NostrFilter {
        queriedAuthors.append(author)
        return base.authorFeedFilter(author: author, limit: limit, until: until)
    }
    func coordinateFilter(author: String, dTag: String) -> NostrFilter {
        base.coordinateFilter(author: author, dTag: dTag)
    }
    func searchFilter(query: String, limit: Int) -> NostrFilter { base.searchFilter(query: query, limit: limit) }
    func tagFeedFilter(tag: String, limit: Int, until: Int?) -> NostrFilter {
        base.tagFeedFilter(tag: tag, limit: limit, until: until)
    }
}

/// A reporter-local hide list a test can add to after the repository is built.
@MainActor
private final class ReportedIds {
    var ids: Set<String> = []
}

/// The profile Recipes tab's data: one `RecipeAuthorSession` per pubkey,
/// through `RecipeRepository`'s reduction, beside My Kitchen's Published list
/// and never on top of it.
///
/// Every repository is constructed with `relays: []`, so nothing here can
/// open a socket.
@MainActor
struct ProfileRecipesSessionTests {

    private let me = String(repeating: "aa", count: 32)
    private let chef = String(repeating: "cc", count: 32)
    private let baker = String(repeating: "dd", count: 32)

    private func recipe(
        id: String,
        author: String,
        dTag: String,
        createdAt: Int = 1_700_000_000
    ) -> NostrEvent {
        NostrEvent(
            id: id,
            pubkey: author,
            kind: RecipeParser.recipeKind,
            createdAt: createdAt,
            tags: [["d", dTag], ["t", "zapcooking"], ["title", dTag]],
            content: profileTestRecipeBody,
            sig: String(repeating: "0", count: 128)
        )
    }

    /// Load a session and wait for its (socketless) fetch to finish.
    private func loaded(_ repo: RecipeRepository, _ author: String) async -> RecipeAuthorSession {
        let session = repo.profileSession(for: author)
        session.load()
        await session.inFlight?.value
        return session
    }

    // MARK: - The tab

    @Test func recipesTab_isFirst_andLabelledRecipes() {
        #expect(ProfileTab.allCases.first == .recipes)
        #expect(ProfileTab.recipes.label == "Recipes")
        #expect(ProfileTab.allCases.count == 11, "this PR removes no tabs")
        #expect(ProfileTab.allCases.dropFirst().first == .notes)
    }

    // MARK: - What the tab shows

    @Test func session_paintsThatAuthorsRecipesFromCache_newestFirst() async {
        let seed = [
            recipe(id: "c1", author: chef, dTag: "peposo"),
            recipe(id: "c2", author: chef, dTag: "shakshuka", createdAt: 1_700_000_010),
            recipe(id: "b1", author: baker, dTag: "focaccia"),
        ]
        let repo = RecipeRepository(relays: [], seedCache: { seed })
        let session = await loaded(repo, chef)

        #expect(session.recipes.map(\.id) == ["c2", "c1"])
        #expect(session.hasLoaded)
        #expect(!session.isLoading)
        // A profile must not touch the main feed.
        #expect(repo.recipes.isEmpty)
        #expect(!repo.hasLoaded)
    }

    @Test func session_withNothingToShow_isLoadedAndEmpty_notStillLoading() async {
        let repo = RecipeRepository(relays: [])
        let session = await loaded(repo, chef)
        #expect(session.recipes.isEmpty)
        #expect(session.hasLoaded, "an author with no recipes must reach the empty line")
    }

    @Test func articles_doNotAppear() async {
        let repo = RecipeRepository(relays: [])
        let session = await loaded(repo, chef)

        // A long-form article carrying the recipe hashtag but no recipe
        // template, and one with no recipe hashtag at all.
        let taggedArticle = NostrEvent(
            id: "art1", pubkey: chef, kind: RecipeParser.recipeKind, createdAt: 1_700_000_500,
            tags: [["d", "why-i-cook"], ["t", "zapcooking"], ["title", "Why I cook"]],
            content: "An essay about cooking. No ingredients, no directions.",
            sig: String(repeating: "0", count: 128)
        )
        let plainArticle = NostrEvent(
            id: "art2", pubkey: chef, kind: RecipeParser.recipeKind, createdAt: 1_700_000_600,
            tags: [["d", "bitcoin-thoughts"], ["title", "Thoughts"]],
            content: profileTestRecipeBody,
            sig: String(repeating: "0", count: 128)
        )
        session.ingest([taggedArticle, plainArticle, recipe(id: "c1", author: chef, dTag: "peposo")])

        #expect(session.recipes.map(\.id) == ["c1"])
    }

    @Test func hiddenRecipes_doNotAppear() async {
        let repo = RecipeRepository(relays: [])
        let session = await loaded(repo, chef)

        let hidden = recipe(id: "h1", author: chef, dTag: "ios-2.3-live-publish-1757000000")
        #expect(HiddenRecipes.isHidden(hidden), "fixture must be on the hide list")
        session.ingest([hidden, recipe(id: "c1", author: chef, dTag: "peposo")])

        #expect(session.recipes.map(\.id) == ["c1"])
        #expect(repo.cached(author: chef, dTag: "ios-2.3-live-publish-1757000000") == nil)
    }

    @Test func hiddenExactCoordinate_doesNotAppear_onItsAuthorsProfile() async throws {
        let coordinate = try #require(HiddenRecipes.coordinates.first)
        let parts = coordinate.split(separator: ":", maxSplits: 2).map(String.init)
        let repo = RecipeRepository(relays: [])
        let session = await loaded(repo, parts[1])

        session.ingest([recipe(id: "h1", author: parts[1], dTag: parts[2])])
        #expect(session.recipes.isEmpty)
    }

    @Test func sameCoordinate_newestVersionWins() async {
        let repo = RecipeRepository(relays: [])
        let session = await loaded(repo, chef)

        session.ingest([
            recipe(id: "v2", author: chef, dTag: "peposo", createdAt: 1_700_000_200),
            recipe(id: "v1", author: chef, dTag: "peposo", createdAt: 1_700_000_100),
        ])
        #expect(session.recipes.map(\.id) == ["v2"])

        // An older copy arriving later must not replace the one on screen.
        session.ingest([recipe(id: "v0", author: chef, dTag: "peposo", createdAt: 1_700_000_000)])
        #expect(session.recipes.map(\.id) == ["v2"])

        // A newer edit does.
        session.ingest([recipe(id: "v3", author: chef, dTag: "peposo", createdAt: 1_700_000_300)])
        #expect(session.recipes.map(\.id) == ["v3"])
    }

    @Test func sameCoordinate_equalCreatedAt_lowerIdWins() async {
        let repo = RecipeRepository(relays: [])
        let session = await loaded(repo, chef)
        session.ingest([
            recipe(id: "bbbb", author: chef, dTag: "peposo"),
            recipe(id: "aaaa", author: chef, dTag: "peposo"),
        ])
        #expect(session.recipes.map(\.id) == ["aaaa"])
    }

    @Test func otherAuthorsEvents_areDropped() async {
        let repo = RecipeRepository(relays: [])
        let session = await loaded(repo, chef)
        session.ingest([
            recipe(id: "c1", author: chef, dTag: "peposo"),
            recipe(id: "b1", author: baker, dTag: "focaccia"),
        ])
        #expect(session.recipes.map(\.id) == ["c1"])
    }

    @Test func mutedAuthor_showsNothing() async {
        let muted = chef
        let repo = RecipeRepository(relays: [], isMuted: { $0 == muted })
        let session = await loaded(repo, chef)
        session.ingest([recipe(id: "c1", author: chef, dTag: "peposo")])
        #expect(session.recipes.isEmpty)
    }

    @Test func load_isOneShot() async {
        let spy = AuthorQuerySpyFormat()
        let repo = RecipeRepository(relays: [], format: spy)
        let session = await loaded(repo, chef)
        session.load()
        session.load()
        await session.inFlight?.value
        #expect(spy.queriedAuthors == [chef], "re-running .task must not re-query")

        session.refresh()
        await session.inFlight?.value
        #expect(spy.queriedAuthors == [chef, chef], "refresh is the re-query")
    }

    @Test func recipeOnAProfile_isCacheFirstForTheReader() async {
        let repo = RecipeRepository(relays: [])
        let session = await loaded(repo, chef)
        session.ingest([recipe(id: "c1", author: chef, dTag: "peposo")])

        #expect(repo.cached(author: chef, dTag: "peposo")?.id == "c1")
        #expect(await repo.requestRecipe(author: chef, dTag: "peposo")?.id == "c1")
    }

    // MARK: - My Kitchen is left alone

    @Test func anotherAuthorsProfile_leavesPublishedAndItsActiveAuthorUntouched() async {
        let seed = [
            recipe(id: "m1", author: me, dTag: "my-bread"),
            recipe(id: "m2", author: me, dTag: "my-soup", createdAt: 1_700_000_010),
            recipe(id: "c1", author: chef, dTag: "peposo"),
        ]
        let repo = RecipeRepository(relays: [], seedCache: { seed })
        repo.loadAuthoredFeed(author: me)
        await repo.authoredInFlight?.value
        #expect(repo.authoredRecipes.map(\.id) == ["m2", "m1"])

        let session = await loaded(repo, chef)
        #expect(session.recipes.map(\.id) == ["c1"])

        #expect(repo.authoredRecipes.map(\.id) == ["m2", "m1"], "Published was overwritten")
        #expect(repo.activeAuthor == me)
        #expect(repo.hasAuthoredLoaded)
        #expect(!repo.isAuthoredLoading)
    }

    @Test func refreshAuthoredFeed_afterAnotherProfile_stillQueriesMyPubkey() async {
        let spy = AuthorQuerySpyFormat()
        let seed = [recipe(id: "m1", author: me, dTag: "my-bread")]
        let repo = RecipeRepository(relays: [], format: spy, seedCache: { seed })
        repo.loadAuthoredFeed(author: me)
        await repo.authoredInFlight?.value

        _ = await loaded(repo, chef)
        #expect(spy.queriedAuthors == [me, chef])

        repo.refreshAuthoredFeed()
        await repo.authoredInFlight?.value

        #expect(spy.queriedAuthors == [me, chef, me], "the refresh asked for someone else's recipes")
        #expect(repo.activeAuthor == me)
        #expect(repo.authoredRecipes.map(\.id) == ["m1"])
    }

    /// My own profile uses a profile session too (as on Android), so it and
    /// Published hold the same recipes without sharing state.
    @Test func ownProfile_usesItsOwnSession_besidePublished() async {
        let seed = [recipe(id: "m1", author: me, dTag: "my-bread")]
        let repo = RecipeRepository(relays: [], seedCache: { seed })
        repo.loadAuthoredFeed(author: me)
        await repo.authoredInFlight?.value
        let session = await loaded(repo, me)

        #expect(session.recipes.map(\.id) == ["m1"])
        #expect(repo.authoredRecipes.map(\.id) == ["m1"])

        session.ingest([recipe(id: "m2", author: me, dTag: "my-soup", createdAt: 1_700_000_010)])
        #expect(session.recipes.map(\.id) == ["m2", "m1"])
        #expect(repo.authoredRecipes.map(\.id) == ["m1"], "a profile ingest leaked into Published")
    }

    // MARK: - Stacked profiles

    @Test func twoStackedProfiles_keepSeparateLists() async {
        let seed = [
            recipe(id: "c1", author: chef, dTag: "peposo"),
            recipe(id: "b1", author: baker, dTag: "focaccia"),
        ]
        let repo = RecipeRepository(relays: [], seedCache: { seed })
        let first = await loaded(repo, chef)
        let second = await loaded(repo, baker)

        #expect(first !== second)
        #expect(first.recipes.map(\.id) == ["c1"], "pushing a second profile changed the first")
        #expect(second.recipes.map(\.id) == ["b1"])

        second.ingest([recipe(id: "b2", author: baker, dTag: "ciabatta", createdAt: 1_700_000_010)])
        #expect(first.recipes.map(\.id) == ["c1"])
        #expect(second.recipes.map(\.id) == ["b2", "b1"])
    }

    @Test func samePubkeyTwiceOnTheStack_sharesOneSession() async {
        let repo = RecipeRepository(relays: [])
        let first = await loaded(repo, chef)
        let again = repo.profileSession(for: chef)
        #expect(first === again)
        #expect(repo.liveProfileSessionCount == 1)
    }

    @Test func session_isReleasedWhenItsScreenLetsGo() async {
        let repo = RecipeRepository(relays: [])
        var session: RecipeAuthorSession? = await loaded(repo, chef)
        weak let released = session
        #expect(repo.liveProfileSessionCount == 1)

        session = nil
        #expect(released == nil, "the repository kept the session alive")
        #expect(repo.liveProfileSessionCount == 0)

        // Coming back to that profile starts clean.
        let fresh = repo.profileSession(for: chef)
        #expect(fresh.recipes.isEmpty)
        #expect(!fresh.hasLoaded)
    }

    // MARK: - Delete and report reach a profile

    @Test func delete_reachesAProfileSession_andBlocksALaggardCopy() async {
        let repo = RecipeRepository(relays: [])
        let mine = await loaded(repo, me)
        let other = await loaded(repo, chef)
        let doomed = recipe(id: "m1", author: me, dTag: "my-bread", createdAt: 1_700_000_100)
        mine.ingest([doomed, recipe(id: "m2", author: me, dTag: "my-soup")])
        other.ingest([recipe(id: "c1", author: chef, dTag: "peposo")])

        repo.removeRecipe(coordinate: RecipeRepository.coordinate(doomed), asOf: doomed.createdAt)

        #expect(mine.recipes.map(\.id) == ["m2"])
        #expect(other.recipes.map(\.id) == ["c1"], "a delete touched an unrelated profile")
        #expect(repo.cached(author: me, dTag: "my-bread") == nil)

        // A relay that has not caught up serves the deleted version again.
        mine.ingest([doomed])
        #expect(mine.recipes.map(\.id) == ["m2"])

        // A strictly newer republish at the coordinate is a new recipe.
        mine.ingest([recipe(id: "m3", author: me, dTag: "my-bread", createdAt: 1_700_000_200)])
        #expect(mine.recipes.map(\.id) == ["m3", "m2"])
    }

    @Test func reportHide_reachesAProfileSession() async {
        let reported = ReportedIds()
        let repo = RecipeRepository(relays: [], isReported: { reported.ids.contains($0.id) })
        let session = await loaded(repo, chef)
        session.ingest([
            recipe(id: "c1", author: chef, dTag: "peposo"),
            recipe(id: "c2", author: chef, dTag: "shakshuka", createdAt: 1_700_000_010),
        ])
        #expect(session.recipes.map(\.id) == ["c2", "c1"])

        reported.ids.insert("c2")
        repo.dropHidden()

        #expect(session.recipes.map(\.id) == ["c1"])
        #expect(repo.cached(author: chef, dTag: "shakshuka") == nil)
    }
}
