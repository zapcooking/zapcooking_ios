import Observation
import SwiftUI

/// Posts their author marked as sensitive (NIP-36, a `content-warning` tag, often without a
/// reason). Recipes aren't covered yet, as on the website. The wording and rules are those of
/// the website's `SensitiveCover.svelte`.
@Observable
@MainActor
final class SensitivePosts {
    static let shared = SensitivePosts()

    nonisolated static let label = "Sensitive content"
    private nonisolated static let longestReason = 120

    /// What the reader chose to see, until the app closes.
    private var shown = Set<String>()

    func show(_ event: NostrEvent) { shown.insert(event.id) }

    func isCovered(_ event: NostrEvent) -> Bool {
        // The recipe check reads the whole text, so it comes last.
        Self.reason(event) != nil && !shown.contains(event.id) && !RecipeParser.isRecipe(event)
    }

    /// The post's words for a line or two about it, where there's no room for the cover.
    func preview(_ event: NostrEvent) -> String { isCovered(event) ? Self.label : event.content }

    /// Nil for a post that isn't marked, and empty when its author gave no reason.
    nonisolated static func reason(_ event: NostrEvent) -> String? {
        guard let tag = event.tags.first(where: { $0.first == "content-warning" }) else { return nil }
        guard tag.count > 1 else { return "" }
        return String(tag[1].trimmingCharacters(in: .whitespacesAndNewlines).prefix(longestReason))
    }
}

/// In place of what's marked, until the reader taps Show. What it covers isn't made before that,
/// so nothing of it loads or plays.
struct SensitiveCover: View {
    let event: NostrEvent

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: "eye.slash").font(.title3).accessibilityHidden(true)
            Text(SensitivePosts.label).fontWeight(.semibold).foregroundStyle(Color.wispOnSurface)
            if let reason = SensitivePosts.reason(event), !reason.isEmpty { Text(reason) }
            Button { SensitivePosts.shared.show(event) } label: {
                Text("Show").fontWeight(.semibold).frame(minWidth: 60, minHeight: 30)
            }
            .buttonStyle(.bordered)
            .tint(Color.wispOnSurface)
            .accessibilityLabel("Show sensitive content")
            .padding(.top, 6)
        }
        .font(.subheadline)
        .foregroundStyle(Color.wispOnSurfaceVariant)
        .multilineTextAlignment(.center)
        .padding(.horizontal, 16)
        .padding(.vertical, 20)
        .frame(maxWidth: .infinity)
        .background(Color.wispSurfaceVariant.opacity(0.3), in: RoundedRectangle(cornerRadius: 12))
    }
}
