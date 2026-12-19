import SwiftUI

/// Opens a pack, with what the card already knows.
struct RecipePackRoute: Hashable {
    let address: RecipeAddress
    var pack: RecipePack?
}

/// A pack in a list. Port of Android `RecipePackCard.kt`.
struct RecipePackCard: View {
    let pack: RecipePack
    let recipeCount: Int
    let author: ProfileData?
    /// The account looking at it.
    let reader: String

    var body: some View {
        NavigationLink(value: RecipePackRoute(address: pack.address, pack: pack)) {
            VStack(alignment: .leading, spacing: 0) {
                RecipePackCover(pack: pack)
                VStack(alignment: .leading, spacing: 4) {
                    Text(pack.title)
                        .font(PackFont.cardTitle)
                        .foregroundStyle(Color.wispOnSurface)
                        .fixedSize(horizontal: false, vertical: true)
                    if !pack.summary.isEmpty {
                        Text(pack.summary)
                            .font(PackFont.small)
                            .foregroundStyle(Color.wispOnSurfaceVariant)
                            .lineLimit(2)
                    }
                    RecipePackByline(pack: pack, recipeCount: recipeCount, author: author)
                        .padding(.top, 4)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(12)
            }
            .background(Color.wispSurfaceVariant.opacity(0.35))
            .clipShape(RoundedRectangle(cornerRadius: 16))
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .contextMenu { PackSafetyActions(pack: pack, reader: reader) }
        .accessibilityLabel([pack.title, pack.authorName(author), RecipePacksText.recipeCount(recipeCount)]
            .joined(separator: ", "))
        .accessibilityActions { PackSafetyActions(pack: pack, reader: reader) }
        .accessibilityIdentifier("recipe-pack-\(pack.address.dTag)")
    }
}

extension RecipePack {
    func authorName(_ profile: ProfileData?) -> String {
        profile?.displayString ?? Nip19.shortNpub(hex: author)
    }
}

struct RecipePackCover: View {
    let pack: RecipePack
    static let pixels: CGFloat = 1200

    var body: some View {
        Color.clear
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay {
                if let image = pack.image {
                    RetryingAsyncImage(
                        url: image, maxPixelSize: Self.pixels,
                        content: { $0.resizable().scaledToFill() },
                        loading: { RecipePosterSkeleton() },
                        failure: { placeholder }
                    )
                } else {
                    placeholder
                }
            }
            .clipped()
            // A photo that fills the frame would also take taps outside it.
            .contentShape(Rectangle())
            .overlay(alignment: .topLeading) {
                Label(RecipePacksText.label, systemImage: "bookmark.fill")
                    .font(PackFont.small.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(.black.opacity(0.55), in: Capsule())
                    .padding(10)
            }
            .accessibilityHidden(true)
    }

    private var placeholder: some View { RecipePlaceholderTile(seed: pack.address.text) }
}

/// Author and number of recipes. On two lines when they don't fit on one.
struct RecipePackByline: View {
    let pack: RecipePack
    let recipeCount: Int
    let author: ProfileData?

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) { parts }
            VStack(alignment: .leading, spacing: 4) { parts }
        }
        .font(PackFont.small)
        .foregroundStyle(Color.wispOnSurfaceVariant)
    }

    @ViewBuilder
    private var parts: some View {
        HStack(spacing: 8) {
            CachedAvatarView(url: author?.picture, size: 20)
            Text(pack.authorName(author)).lineLimit(1)
        }
        Text(RecipePacksText.recipeCount(recipeCount)).fixedSize()
    }
}
