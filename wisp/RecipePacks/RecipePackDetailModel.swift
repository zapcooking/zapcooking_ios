import Foundation
import Observation

/// One pack's screen. Port of Android `RecipePackDetailViewModel.kt`, except that
/// the recipes load together, and one that couldn't be loaded isn't called missing.
@Observable
@MainActor
final class RecipePackDetailModel {

    enum PackState: Equatable { case loading, shown, notFound, failed }
    enum RecipeState: Equatable { case loading, loaded, notFound, failed }

    let address: RecipeAddress
    private(set) var pack: RecipePack?
    private(set) var state: PackState

    /// The newest version of each recipe, with a valid signature.
    private var events: [RecipeAddress: NostrEvent] = [:]
    private var recipeStates: [RecipeAddress: RecipeState] = [:]

    @ObservationIgnored private let env: RecipePacksEnvironment
    @ObservationIgnored private let loader: RecipePackLoader
    @ObservationIgnored private let repository: RecipeRepository
    @ObservationIgnored private var started = false
    /// The newest version of the pack seen, also when its author has emptied it.
    @ObservationIgnored private var newest: NostrEvent?

    /// `pack` is what the card already had.
    init(
        address: RecipeAddress, pack: RecipePack? = nil,
        env: RecipePacksEnvironment? = nil, repository: RecipeRepository? = nil
    ) {
        let env = env ?? .live
        self.address = address
        self.pack = pack
        newest = pack?.event
        self.env = env
        self.repository = repository ?? .shared
        loader = RecipePackLoader(env: env)
        state = pack == nil ? .loading : .shown
    }

    // MARK: - Loading

    /// The screen is showing, or showing again.
    func open() {
        if !started {
            started = true
            repository.hold(self)
            Task { await loadPack() }
        }
        loadNewRecipes()
    }

    func retryPack() {
        guard state == .failed else { return }
        state = .loading
        Task { await loadPack() }
    }

    /// Asks only for the recipes that couldn't be loaded.
    func retryRecipes() {
        loadRecipes(shownRecipes.filter { recipeStates[$0] == .failed })
    }

    private func loadPack() async {
        let stored = await env.storedPacks().filter { RecipeAddress(of: $0) == address && $0.hasValidSignature() }
        for event in stored { take(event) }
        let found = await loader.packs([address])[address] ?? .init()
        if let event = found.event {
            env.keep([event])
            take(event)
        }
        if pack == nil { state = found.provesNone ? .notFound : .failed }
    }

    private func take(_ event: NostrEvent) {
        guard PlannerLogic.isNewer(event, than: newest) else { return }
        newest = event
        // Nil when its author has emptied it.
        pack = RecipePack(event)
        guard pack != nil else { return }
        state = .shown
        loadNewRecipes()
    }

    /// Recipes that haven't been asked for: all of them at first, then what a newer
    /// version of the pack adds, or an author who isn't muted any more.
    private func loadNewRecipes() {
        loadRecipes(shownRecipes.filter { recipeStates[$0] == nil })
    }

    private func loadRecipes(_ addresses: [RecipeAddress]) {
        guard !addresses.isEmpty else { return }
        for address in addresses {
            recipeStates[address] = .loading
            if let held = repository.cached(author: address.author, dTag: address.dTag) { take(address, held) }
        }
        Task {
            let wanted = Set(addresses)
            for event in await env.storedRecipes() {
                let address = RecipeAddress(of: event)
                if wanted.contains(address), event.hasValidSignature() { take(address, event) }
            }
            let found = await loader.recipes(addresses) { [weak self] in self?.take($0, $1) }
            for address in addresses where recipe(address) == nil {
                recipeStates[address] = found[address]?.provesNone == true ? .notFound : .failed
            }
        }
    }

    private func take(_ address: RecipeAddress, _ event: NostrEvent) {
        guard PlannerLogic.isNewer(event, than: events[address]), !repository.isDeleted(event) else { return }
        events[address] = event
        // Deleting a recipe leaves a blank one behind. Wait for the read to end
        // before saying it can't be found.
        recipeStates[address] = RecipeParser.isRecipe(event) ? .loaded : .loading
    }

    // MARK: - Showing

    /// What this reader can see, in the pack's order.
    var shownRecipes: [RecipeAddress] { pack.map { env.visibility.recipes(in: $0) } ?? [] }

    /// Nil while it loads, and when it isn't a recipe.
    func recipe(_ address: RecipeAddress) -> NostrEvent? {
        events[address].flatMap { RecipeParser.isRecipe($0) ? $0 : nil }
    }

    func recipeState(_ address: RecipeAddress) -> RecipeState { recipeStates[address] ?? .loading }

    func count(_ state: RecipeState) -> Int { shownRecipes.count { recipeState($0) == state } }

    /// The reader muted or reported this pack or its author.
    var isHidden: Bool { env.visibility.isHidden(address) }
}

extension RecipePackDetailModel: RecipeHolder {
    func heldRecipe(_ coordinate: String) -> NostrEvent? {
        RecipeAddress(coordinate, kind: RecipeParser.recipeKind).flatMap(recipe)
    }

    func dropRecipe(_ coordinate: String) {
        guard let address = RecipeAddress(coordinate, kind: RecipeParser.recipeKind), events[address] != nil else { return }
        events[address] = nil
        recipeStates[address] = .notFound
    }
}
