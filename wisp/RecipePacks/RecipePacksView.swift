import SwiftUI

/// Discover, Mine and Saved. Port of Android's packs tab in `RecipeFeedScreen.kt`.
struct RecipePacksView: View {
    @Bindable var model: RecipePacksModel
    let env: RecipePacksEnvironment

    @State private var profiles: [String: ProfileData] = [:]

    var body: some View {
        let tab = model.tab
        let screen = model.screen(tab)
        VStack(spacing: 0) {
            tabs
            ScrollView { content(screen, tab).padding(16) }
                .refreshable { await model.refresh(tab) }
                // Each tab starts at its own top.
                .id(tab)
        }
        .background(Color.wispBackground)
        .onAppear { model.open(tab) }
        .onChange(of: tab) { _, tab in model.open(tab) }
        .onChange(of: problem(screen)) { _, problem in
            if let problem { AccessibilityNotification.Announcement(problem).post() }
        }
        .task(id: authors(screen)) {
            let missing = authors(screen).filter { profiles[$0] == nil }
            guard !missing.isEmpty else { return }
            profiles.merge(await env.profiles(missing)) { $1 }
        }
    }

    private var tabs: some View {
        HStack(spacing: 0) {
            ForEach(RecipePacksTab.allCases) { tab in
                PackTabButton(title: RecipePacksText.title(tab), isSelected: model.tab == tab) { model.tab = tab }
                    .accessibilityIdentifier("packs-tab-\(tab.rawValue)")
            }
        }
        .padding(.horizontal, 8)
        // Three words share the width. Past this size the longest would shrink alone.
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
    }

    @ViewBuilder
    private func content(_ screen: RecipePacksScreen, _ tab: RecipePacksTab) -> some View {
        switch screen {
        case .loading:
            grid { ForEach(0..<6, id: \.self) { _ in
                RecipePosterSkeleton().aspectRatio(16.0 / 12.0, contentMode: .fit)
            } }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Fetching recipe packs")
        case .none:
            PackMessage(text: RecipePacksText.none(tab))
        case .failed:
            PackMessage(text: RecipePacksText.couldNotLoad) { retry(tab) }
        case .onlyNotices(let notices):
            PackMessage(
                text: notices.map(RecipePacksText.notice).joined(separator: "\n"),
                onRetry: notices.contains(where: \.canRetry) ? { retry(tab) } : nil
            )
        case .packs(let packs, let notices):
            VStack(spacing: 16) {
                ForEach(notices, id: \.self) { notice in
                    // One button is enough when there are several lines.
                    let retries = notice == notices.first(where: \.canRetry)
                    PackNotice(text: RecipePacksText.notice(notice), onRetry: retries ? { retry(tab) } : nil)
                }
                grid {
                    ForEach(packs) { pack in
                        RecipePackCard(
                            pack: pack, recipeCount: model.recipeCount(pack),
                            author: profiles[pack.author], reader: model.pubkey
                        )
                    }
                }
            }
        }
    }

    private func grid(@ViewBuilder _ content: () -> some View) -> some View {
        LazyVGrid(
            columns: [GridItem(.adaptive(minimum: 280), spacing: 16, alignment: .top)], spacing: 16, content: content
        )
    }

    private func retry(_ tab: RecipePacksTab) { Task { await model.refresh(tab) } }

    private func authors(_ screen: RecipePacksScreen) -> [String] {
        guard case .packs(let packs, _) = screen else { return [] }
        return Array(Set(packs.map(\.author))).sorted()
    }

    /// What VoiceOver should say by itself.
    private func problem(_ screen: RecipePacksScreen) -> String? {
        switch screen {
        case .failed: RecipePacksText.couldNotLoad
        case .onlyNotices(let notices), .packs(_, let notices):
            notices.isEmpty ? nil : notices.map(RecipePacksText.notice).joined(separator: " ")
        case .loading, .none: nil
        }
    }
}

/// An underlined tab, at least 44 points high.
struct PackTabButton: View {
    let title: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(title)
                .font(PackFont.body.weight(isSelected ? .semibold : .regular))
                .foregroundStyle(isSelected ? Color.wispPrimary : Color.wispOnSurfaceVariant)
                .lineLimit(1)
                .minimumScaleFactor(0.6)
                .frame(maxWidth: .infinity, minHeight: 44)
                .overlay(alignment: .bottom) {
                    Rectangle().fill(isSelected ? Color.wispPrimary : .clear).frame(height: 2)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? [.isSelected] : [])
    }
}
