import SwiftUI

/// Everything the pack screens say. Android's text where it has any; the rest is new
/// and needs Seth's approval before `FeatureFlags.recipePacksEnabled` goes on.
enum RecipePacksText {
    static let tryAgain = "Try again"
    static let label = "Recipe Pack"
    static let couldNotLoad = "Recipe packs couldn't be loaded. Check your connection and try again."
    static let packCouldNotLoad = "This pack couldn't be loaded. Check your connection and try again."
    static let packNotFound = "This pack couldn't be found. It may have been deleted."

    static func title(_ tab: RecipePacksTab) -> String {
        switch tab {
        case .discover: "Discover"
        case .mine: "Mine"
        case .saved: "Saved"
        }
    }

    static func none(_ tab: RecipePacksTab) -> String {
        switch tab {
        case .discover: "No recipe packs found"
        case .mine: "You have not published any packs"
        case .saved: "No saved packs yet. Packs you save on zap.cooking show up here."
        }
    }

    static func notice(_ notice: RecipePacksNotice) -> String {
        switch notice {
        case .mayBeMissing: "Some packs may be missing."
        case .savedNotLoaded(let count): "\(count) saved \(count == 1 ? "pack" : "packs") couldn't be loaded."
        case .savedNotFound(let count): "\(count) saved \(count == 1 ? "pack" : "packs") couldn't be found."
        }
    }

    static func recipeCount(_ count: Int) -> String { "\(count) \(count == 1 ? "recipe" : "recipes")" }
    static func recipesNotLoaded(_ count: Int) -> String { "Couldn't load \(recipeCount(count))" }
    static func recipesNotFound(_ count: Int) -> String { "\(recipeCount(count)) couldn't be found." }
}

/// The app's text sizes (`AppFont`), as text styles, so packs also follow the size
/// set in iOS Settings.
@MainActor
enum PackFont {
    private static var large: Bool { AppSettings.shared.largeText }
    static var title: Font { (large ? Font.title3 : .headline).weight(.semibold) }
    static var cardTitle: Font { (large ? Font.body : .callout).weight(.semibold) }
    static var body: Font { large ? .body : .subheadline }
    static var small: Font { large ? .footnote : .caption }
}

/// A line that may have a Try again button. The button goes below when it doesn't
/// fit.
struct PackNotice: View {
    let text: String
    var onRetry: (() -> Void)?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { parts }
            VStack(alignment: .leading, spacing: 0) { parts }
        }
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .padding(.horizontal, 12)
        .background(Color.wispSurfaceVariant.opacity(0.5), in: RoundedRectangle(cornerRadius: 12))
    }

    @ViewBuilder
    private var parts: some View {
        Text(text)
            .font(PackFont.body)
            .foregroundStyle(Color.wispOnSurface)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 8)
        if let onRetry { PackRetryButton(action: onRetry) }
    }
}

struct PackRetryButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Text(RecipePacksText.tryAgain)
                .font(PackFont.body.weight(.medium))
                .foregroundStyle(Color.wispPrimary)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("packs-try-again")
    }
}

/// A message in place of the content.
struct PackMessage: View {
    let text: String
    var onRetry: (() -> Void)?

    var body: some View {
        VStack(spacing: 8) {
            Text(text)
                .font(PackFont.body)
                .foregroundStyle(Color.wispOnSurfaceVariant)
                .multilineTextAlignment(.center)
            if let onRetry { PackRetryButton(action: onRetry) }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 24)
        .padding(.top, 96)
    }
}

/// Report and Mute User, with the same labels and behavior as on a recipe. Nothing on
/// the reader's own pack.
struct PackSafetyActions: View {
    let pack: RecipePack
    let reader: String

    static func isOffered(_ pack: RecipePack, to reader: String) -> Bool { pack.author != reader }

    var body: some View {
        if Self.isOffered(pack, to: reader) {
            Button(role: .destructive) {
                ReportPresenter.shared.present(.event(pack.event))
            } label: {
                Label("Report", systemImage: "flag")
            }
            .accessibilityIdentifier("report-recipe-pack")
            Button(role: .destructive) {
                MuteRepository.shared.blockUser(
                    pack.event.pubkey, context: .event(id: pack.event.id, kind: pack.event.kind)
                )
            } label: {
                Label("Mute User", systemImage: "person.crop.circle.badge.xmark")
            }
            .accessibilityIdentifier("block-recipe-pack")
        }
    }
}
