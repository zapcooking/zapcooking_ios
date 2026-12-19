import SwiftUI

/// One pack and its recipes. Port of Android `RecipePackDetailScreen.kt`.
struct RecipePackView: View {
    let reader: String
    let env: RecipePacksEnvironment

    @State private var model: RecipePackDetailModel
    @State private var author: ProfileData?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.horizontalSizeClass) private var sizeClass

    init(
        route: RecipePackRoute, reader: String,
        env: RecipePacksEnvironment? = nil, repository: RecipeRepository? = nil
    ) {
        let env = env ?? .live
        self.reader = reader
        self.env = env
        _model = State(initialValue: RecipePackDetailModel(
            address: route.address, pack: route.pack, env: env, repository: repository
        ))
    }

    private var columns: [GridItem] {
        Array(repeating: GridItem(.flexible(), spacing: 12), count: sizeClass == .regular ? 3 : 2)
    }

    var body: some View {
        VStack(spacing: 0) {
            topBar
            ScrollView { content.padding(16) }
        }
        .background(Color.wispBackground)
        .toolbar(.hidden, for: .navigationBar)
        .swipeBackFromLeftEdge()
        .onAppear { model.open() }
        .onChange(of: model.isHidden) { _, isHidden in if isHidden { dismiss() } }
        .onChange(of: problem) { _, problem in
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
        .task(id: model.address) { author = await env.profiles([model.address.author])[model.address.author] }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            BackChevronButton { dismiss() }
            Text(model.pack?.title ?? RecipePacksText.label)
                .font(AppFont.titleMedium)
                .foregroundStyle(Color.wispOnSurface)
                .lineLimit(1)
            Spacer(minLength: 0)
            if let pack = model.pack, PackSafetyActions.isOffered(pack, to: reader) {
                Menu {
                    PackSafetyActions(pack: pack, reader: reader)
                } label: {
                    Image(systemName: "ellipsis")
                        .foregroundStyle(Color.wispOnSurfaceVariant)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .accessibilityLabel("More options")
                .accessibilityIdentifier("recipe-pack-menu")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private var content: some View {
        if let pack = model.pack {
            VStack(alignment: .leading, spacing: 16) {
                header(pack)
                let failed = model.count(.failed), notFound = model.count(.notFound)
                if failed > 0 {
                    PackNotice(text: RecipePacksText.recipesNotLoaded(failed)) { model.retryRecipes() }
                }
                if notFound > 0 { PackNotice(text: RecipePacksText.recipesNotFound(notFound)) }
                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(model.shownRecipes, id: \.self) { address in
                        if let recipe = model.recipe(address) {
                            RecipeCardView(event: recipe)
                        } else if model.recipeState(address) == .loading {
                            RecipePosterSkeleton()
                                .aspectRatio(2.0 / 3.0, contentMode: .fit)
                                .accessibilityLabel("Loading recipe")
                        }
                    }
                }
            }
        } else {
            switch model.state {
            case .notFound: PackMessage(text: RecipePacksText.packNotFound)
            case .failed: PackMessage(text: RecipePacksText.packCouldNotLoad) { model.retryPack() }
            case .loading, .shown:
                ProgressView()
                    .tint(Color.wispPrimary)
                    .frame(maxWidth: .infinity)
                    .padding(.top, 96)
                    .accessibilityLabel("Loading recipe pack")
            }
        }
    }

    private func header(_ pack: RecipePack) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            RecipePackCover(pack: pack).clipShape(RoundedRectangle(cornerRadius: 16))
            Text(pack.title)
                .font(PackFont.title)
                .foregroundStyle(Color.wispOnSurface)
                .accessibilityAddTraits(.isHeader)
            if !pack.summary.isEmpty {
                Text(pack.summary).font(PackFont.body).foregroundStyle(Color.wispOnSurfaceVariant)
            }
            RecipePackByline(pack: pack, recipeCount: model.shownRecipes.count, author: author)
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var problem: String? {
        switch model.state {
        case .failed: return RecipePacksText.packCouldNotLoad
        case .notFound: return RecipePacksText.packNotFound
        case .loading: return nil
        case .shown:
            let failed = model.count(.failed)
            return failed > 0 ? RecipePacksText.recipesNotLoaded(failed) : nil
        }
    }
}
