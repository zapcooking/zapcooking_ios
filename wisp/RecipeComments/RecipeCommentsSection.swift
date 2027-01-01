import Combine
import SwiftUI

/// What the comments say. The website's words, apart from `couldNotLoad` and `tryAgain`,
/// which need Seth's approval before `FeatureFlags.recipeCommentsEnabled` goes on.
nonisolated enum RecipeCommentsText {
    static let title = "Comments"
    static let write = "Write a comment..."
    static let none = "No comments yet. Be the first to comment!"
    /// For someone who can't write one.
    static let noneReadOnly = "No comments yet."
    static let couldNotLoad = "Couldn't load comments."
    static let tryAgain = "Try again"
    static func title(count: Int) -> String { count == 0 ? title : "\(title) (\(count))" }
    static func replying(to name: String) -> String { "Replying to \(name)" }
}

/// The thread under a recipe. It goes in the recipe screen's `LazyVStack`, so a long
/// thread draws only what's on screen.
struct RecipeCommentsSection: View {
    let viewModel: RecipeCommentsViewModel
    /// Nil for someone who can't write one.
    let onWrite: (() -> Void)?
    let onProfileTap: (String) -> Void
    let onNoteTap: (_ eventId: String, _ author: String) -> Void
    let onHashtagTap: (String) -> Void
    let onRetry: () -> Void

    var body: some View {
        Divider()
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        Text(RecipeCommentsText.title(count: viewModel.rows.count))
            .font(AppFont.titleMedium)
            .foregroundStyle(Color.wispOnSurface)
            .accessibilityAddTraits(.isHeader)
            .accessibilityIdentifier("recipe-comments-title")
            .padding(.horizontal, 16)
            .padding(.vertical, 8)

        if let onWrite {
            Button(action: onWrite) {
                Text(RecipeCommentsText.write)
                    .font(AppFont.bodyMedium)
                    .foregroundStyle(Color.wispOnSurfaceVariant)
                    .multilineTextAlignment(.leading)
                    .padding(12)
                    .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    .background(Color.wispSurfaceVariant.opacity(0.45), in: RoundedRectangle(cornerRadius: 10))
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .accessibilityIdentifier("recipe-comments-write")
        }

        // Comments already showing say enough, also when a refresh failed.
        if viewModel.rows.isEmpty {
            placeholder
        }
        ForEach(viewModel.rows) { row in
            PostCardView(
                event: row.event,
                profile: viewModel.profiles[row.event.pubkey],
                profiles: viewModel.profiles,
                showReplyContext: row.answers != nil,
                replyToLabelOverride: row.answers.map { RecipeCommentsText.replying(to: viewModel.name($0)) },
                inRecipeThread: true,
                onProfileTap: onProfileTap,
                onNoteTap: { onNoteTap($0, row.event.pubkey) },
                onHashtagTap: onHashtagTap
            )
            .padding(.leading, CGFloat(min(row.depth, RecipeComments.maxIndent)) * 24)
            .onAppear { EngagementRepository.shared.markVisible(event: row.event) }
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        switch viewModel.status {
        case .loading:
            ProgressView()
                .tint(Color.wispPrimary)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 24)
        case .loaded:
            message(onWrite != nil ? RecipeCommentsText.none : RecipeCommentsText.noneReadOnly)
        case .failed:
            message(RecipeCommentsText.couldNotLoad)
            Button(RecipeCommentsText.tryAgain, action: onRetry)
                .font(AppFont.bodyMedium)
                .foregroundStyle(Color.wispPrimary)
                .frame(minHeight: 44)
                .contentShape(Rectangle())
                .buttonStyle(.plain)
                .padding(.horizontal, 16)
                .accessibilityIdentifier("recipe-comments-retry")
        }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(AppFont.bodyMedium)
            .foregroundStyle(Color.wispOnSurfaceVariant)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
    }
}

/// Follows what changes a thread that's already on screen: a comment written here, one
/// deleted here, and the cook's blocks, reports and muted words. Split off the recipe
/// screen's modifiers so its `body` stays quick to type-check.
struct RecipeCommentsUpdates: ViewModifier {
    let comments: RecipeCommentsViewModel

    func body(content: Content) -> some View {
        if FeatureFlags.recipeCommentsEnabled {
            content
                .onReceive(NotificationCenter.default.publisher(for: .nostrEventPublished).receive(on: RunLoop.main)) {
                    if let event = $0.userInfo?["event"] as? NostrEvent { comments.published(event) }
                }
                .onReceive(changes) { _ in comments.rebuild() }
        } else {
            content
        }
    }

    private var changes: some Publisher<Notification, Never> {
        let center = NotificationCenter.default
        return center.publisher(for: .safetyFilterChanged)
            .merge(with: center.publisher(for: .contentHidden), center.publisher(for: .eventDeletionRecorded))
            .receive(on: RunLoop.main)
    }
}
