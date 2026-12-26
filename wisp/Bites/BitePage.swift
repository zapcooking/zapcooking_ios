import Foundation
import Observation
import SwiftUI

/// A clip opened on its own, from a link or a post. A relay can keep serving a deleted clip, so
/// its creator's deletion is looked for before it's shown. An answer that comes late still takes
/// it down.
@Observable
@MainActor
final class BitePage {
    enum Look { case checking, shown, deleted, deletedByYou }

    @ObservationIgnored private let deletion: BiteDeletion
    @ObservationIgnored private let trail: BiteTrail
    /// Whether this phone already knows of the creator's deletion.
    @ObservationIgnored private let isKnown: (NostrEvent) -> Bool
    /// The versions found to be deleted, and not to be. Coming back to the page doesn't start over.
    private var gone: String?
    private var shown: String?
    @ObservationIgnored private var checked: String?

    init(
        _ deletion: BiteDeletion? = nil,
        trail: BiteTrail? = nil,
        isKnown: @escaping (NostrEvent) -> Bool = { DeletionTracker.shared.isDeleted(eventId: $0.id, author: $0.pubkey) }
    ) {
        self.deletion = deletion ?? BiteDeletion()
        self.trail = trail ?? .shared
        self.isKnown = isKnown
    }

    /// Never while Bites is off, so none of this does anything then.
    static func isClip(_ event: NostrEvent?) -> Bool {
        FeatureFlags.bitesEnabled && event.map { BiteRules.clipKinds.contains($0.kind) } == true
    }

    /// `link`: the address or id the page was opened with. Your own deleted clip often can't be
    /// found again, and is still said to be deleted. Nobody else's is, only for being missing.
    func look(at clip: NostrEvent?, link: String) -> Look {
        let byYou = trail.deletions.contains { request in
            guard let clip else { return request.tags.contains { $0.count > 1 && ["a", "e"].contains($0[0]) && $0[1] == link } }
            return BiteRules.isDeleted(clip, by: request)
        }
        if byYou { return .deletedByYou }
        guard let clip else { return gone == nil ? .shown : .deleted }
        if clip.id == gone { return .deleted }
        return clip.id == shown ? .shown : .checking
    }

    func check(_ clip: NostrEvent, seenOn: [String]) async {
        guard clip.id != gone, clip.id != checked else { return }
        if isKnown(clip) {
            gone = clip.id
            return
        }
        let deleted = await deletion.isDeleted(clip, seenOn: seenOn) { self.shown = clip.id }
        // The page was left before the relays were done.
        guard !Task.isCancelled else { return }
        if deleted {
            gone = clip.id
        } else {
            shown = clip.id
            checked = clip.id
        }
    }
}

/// Remembered until the app closes: the relays that links to clips named, and the clips deleted
/// on this phone.
@Observable
@MainActor
final class BiteTrail {
    static let shared = BiteTrail()

    private(set) var deletions: [NostrEvent] = []
    @ObservationIgnored private var named: [String: [String]] = [:]

    func add(_ deletion: NostrEvent) { deletions.append(deletion) }

    /// Deleting the clip later, from any screen, has to reach these too.
    func link(to event: NostrEvent, names relays: [String]) {
        guard BiteRules.clipKinds.contains(event.kind), !relays.isEmpty else { return }
        named[BiteRules.clipKey(event)] = relays
    }

    /// What its link named, and where it was seen.
    func relays(of clip: NostrEvent) -> [String] {
        (named[BiteRules.clipKey(clip)] ?? []) + NoteSourceTracker.shared.relays(for: clip.id)
    }
}

/// In place of a clip that was deleted, or while that's being checked.
struct BitePageView: View {
    let look: BitePage.Look
    let moreBites: () -> Void

    var body: some View {
        // Scrolls when the largest text doesn't fit a phone on its side.
        GeometryReader { space in
            ScrollView {
                VStack(spacing: 16) {
                    if look == .checking {
                        ProgressView().tint(Color.wispPrimary).accessibilityLabel(BitesText.loading)
                    } else {
                        Text(look == .deletedByYou ? BitesText.deletedPage : BitesText.deletedByCreator)
                            .font(AppFont.bodyLarge)
                            .foregroundStyle(Color.wispOnSurface)
                            .multilineTextAlignment(.center)
                        Button(action: moreBites) { Text(BitesText.moreBites).frame(minHeight: 30) }
                            .buttonStyle(.bordered)
                            .tint(Color.wispPrimary)
                    }
                }
                .padding(24)
                .frame(maxWidth: .infinity, minHeight: space.size.height)
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .background(Color.wispBackground)
    }
}

/// Under a clip on its own page: its recipe, once found, and the feed it belongs to.
struct BitePageLinks: View {
    let clip: NostrEvent
    let viewRecipe: (BiteRecipe) -> Void
    let moreBites: () -> Void

    @State private var recipe: BiteRecipe?

    var body: some View {
        // Below each other when the text is too large for one line.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 10) { buttons }
            VStack(alignment: .leading, spacing: 10) { buttons }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .task(id: clip.id) { recipe = await BitesModel().recipe(of: clip) }
    }

    @ViewBuilder
    private var buttons: some View {
        if let recipe {
            Button { viewRecipe(recipe) } label: {
                Label(BitesText.viewRecipe, systemImage: "fork.knife").frame(minHeight: 30)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.wispPrimary)
        }
        Button(action: moreBites) { Text(BitesText.moreBites).frame(minHeight: 30) }
            .buttonStyle(.bordered)
            .tint(Color.wispPrimary)
    }
}
