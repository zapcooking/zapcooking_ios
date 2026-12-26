import SwiftUI

/// Choose a saved or published recipe for a meal. Port of Android
/// `RecipePickerSheet.kt`.
struct RecipePickerView: View {
    let pubkey: String
    let canPick: Bool
    let recipes: RecipeRepository
    let bookmarks: RecipeBookmarkRepository
    var onPick: (PlannerRecipe) -> Void
    /// Without these, an empty list has no button.
    var onBrowseRecipes: (() -> Void)?
    var onCreateRecipe: (() -> Void)?

    private enum Source: String, CaseIterable, Identifiable {
        case saved = "Saved"
        case published = "Published"
        var id: Self { self }
    }

    @State private var source: Source = .saved
    @State private var query = ""
    /// Recipes looked up for this picker, by address.
    @State private var found: [String: PlannerRecipe] = [:]

    private var savedAddresses: [String] {
        guard bookmarks.owner == pubkey else { return [] }
        return RecipePickerLogic.savedAddresses(bookmarks.lists, by: pubkey)
    }

    private var content: RecipePickerLogic.Content {
        switch source {
        case .saved:
            let rows = savedAddresses.map { address in
                found[address] ?? PlannerRecipe.held(address, in: recipes)
                    ?? PlannerRecipe(address: address, title: RecipePickerLogic.titleFallback(address))
            }
            let isMine = bookmarks.owner == pubkey
            return RecipePickerLogic.content(
                rows, query: query,
                isLoading: !isMine || bookmarks.isLoading || !bookmarks.hasLoaded,
                isKnown: bookmarks.loadConfirmed
            )
        case .published:
            let rows = recipes.authoredRecipes.filter { $0.pubkey == pubkey }.map {
                PlannerRecipe(RecipeRepository.coordinate($0), $0)
            }
            return RecipePickerLogic.content(
                rows, query: query, isLoading: !recipes.hasAuthoredLoaded, isKnown: true
            )
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            Picker("Recipes", selection: $source) {
                ForEach(Source.allCases) { Text($0.rawValue).tag($0) }
            }
            .pickerStyle(.segmented)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(Color.wispOnSurfaceVariant)
                    .accessibilityHidden(true)
                TextField("Search recipes…", text: $query)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .accessibilityIdentifier("planner-picker-search")
            }
            .font(PlannerFont.body)
            .padding(12)
            .background(Color.wispSurface, in: RoundedRectangle(cornerRadius: 10))
            .padding(.horizontal, 16)
            .padding(.bottom, 8)

            switch content {
            case .loading:
                ProgressView().tint(Color.wispPrimary)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            case .rows(let rows):
                ScrollView {
                    LazyVStack(spacing: 4) { ForEach(rows) { row($0) } }
                        .padding(.horizontal, 8)
                        .padding(.bottom, 16)
                }
            case .noMatch(let query):
                message("No recipes match “\(query)”.")
            case .empty where source == .saved:
                message("No saved recipes yet.", "Browse recipes to save some", onBrowseRecipes)
            case .empty:
                message("You haven't published any recipes yet.", "Create a recipe", onCreateRecipe)
            case .failed:
                message(PlannerText.savedRecipesFailed, PlannerText.tryAgain) {
                    Task { await bookmarks.load(pubkey: pubkey) }
                }
            }
        }
        .background(Color.wispBackground)
        .navigationTitle("Choose a recipe")
        .navigationBarTitleDisplayMode(.inline)
        .task {
            guard bookmarks.owner == pubkey || bookmarks.owner == nil else { return }
            bookmarks.paintFromCache(pubkey: pubkey)
            if !bookmarks.isLoading, !bookmarks.loadConfirmed { await bookmarks.load(pubkey: pubkey) }
        }
        .task(id: savedAddresses) { await lookUp(savedAddresses) }
        .task(id: source) { if source == .published { recipes.loadAuthoredFeed(author: pubkey) } }
    }

    private func row(_ recipe: PlannerRecipe) -> some View {
        Button { onPick(recipe) } label: {
            HStack(spacing: 12) {
                if let image = recipe.image {
                    PlannerThumbnail(url: image, size: 40)
                } else {
                    Text("🍽")
                        .frame(width: 40, height: 40)
                        .background(Color.wispSurfaceVariant, in: RoundedRectangle(cornerRadius: 8))
                        .accessibilityHidden(true)
                }
                Text(recipe.title)
                    .font(PlannerFont.body)
                    .foregroundStyle(Color.wispOnSurface)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
            }
            .padding(8)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canPick)
        .accessibilityLabel(recipe.title)
    }

    private func message(_ text: String, _ button: String? = nil, _ action: (() -> Void)? = nil) -> some View {
        VStack(spacing: 8) {
            Text(text).font(PlannerFont.body).foregroundStyle(Color.wispOnSurface)
            if let button, let action {
                Button(action: action) {
                    Text(button)
                        .font(PlannerFont.body.weight(.medium))
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .foregroundStyle(Color.wispPrimary)
            }
        }
        .multilineTextAlignment(.center)
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    /// Fill in titles and photos, a few at a time: someone can have hundreds saved.
    private func lookUp(_ addresses: [String]) async {
        let missing = addresses.filter { found[$0] == nil && PlannerRecipe.held($0, in: recipes) == nil }
        await withTaskGroup(of: PlannerRecipe?.self) { group in
            for (index, address) in missing.enumerated() {
                if index >= 6, let recipe = await group.next() ?? nil { found[recipe.address] = recipe }
                guard !Task.isCancelled else { return }
                group.addTask { await PlannerRecipe.find(address, in: recipes) }
            }
            for await recipe in group { if let recipe { found[recipe.address] = recipe } }
        }
    }
}
