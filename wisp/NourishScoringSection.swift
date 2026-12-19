import SwiftUI

/// Where the score card goes, for a recipe without one.
struct NourishScoringSection: View {
    let step: NourishStep
    let onScore: () -> Void

    var body: some View {
        if case .done(let score) = step {
            NourishCard(score: score)
        } else {
            VStack(alignment: .leading, spacing: 10) {
                Divider()
                Text(NourishScoringText.title)
                    .font(AppFont.titleMedium)
                    .foregroundStyle(Color.wispOnSurface)
                    .accessibilityAddTraits(.isHeader)
                content
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch step {
        case .ready, .checking, .askingConsent:
            message(NourishScoringText.offer)
            HStack(spacing: 12) {
                button(NourishScoringText.button, id: "nourish-score")
                    .disabled(step != .ready)
                if step == .checking { ProgressView().tint(Color.wispPrimary) }
            }
        case .scoring:
            HStack(spacing: 10) {
                ProgressView().tint(Color.wispPrimary).accessibilityHidden(true)
                message(NourishScoringText.scoring)
            }
            .frame(minHeight: 44)
            .accessibilityIdentifier("nourish-scoring")
        case .membersOnly:
            message(NourishScoringText.membersOnly)
            CookPlusMembershipLink()
        case .problem(let problem):
            message(NourishScoringText.problem(problem))
            button(NourishScoringText.retry, id: "nourish-retry")
        case .done:
            EmptyView()
        }
    }

    private func message(_ text: String) -> some View {
        Text(text)
            .font(AppFont.bodyLarge)
            .foregroundStyle(Color.wispOnSurfaceVariant)
            .fixedSize(horizontal: false, vertical: true)
    }

    private func button(_ title: String, id: String) -> some View {
        Button(action: onScore) {
            Text(title)
                .font(AppFont.titleMedium)
                .frame(minHeight: 30)
        }
        .buttonStyle(.borderedProminent)
        .tint(Color.wispPrimary)
        .accessibilityIdentifier(id)
    }
}

extension View {
    /// The parts of scoring that belong to the whole page: the AI consent step,
    /// VoiceOver, and telling the scorer when the page comes and goes.
    func nourishScoring(_ scorer: NourishScorer, key: String, step: NourishStep?) -> some View {
        modifier(NourishScoringPage(scorer: scorer, key: key, step: step))
    }
}

private struct NourishScoringPage: ViewModifier {
    let scorer: NourishScorer
    let key: String
    let step: NourishStep?

    func body(content: Content) -> some View {
        content
            .onAppear { scorer.opened(key) }
            .onDisappear { scorer.closed(key) }
            .onChange(of: step) { _, new in
                if let text = NourishScoringText.announcement(new) {
                    AccessibilityNotification.Announcement(text).post()
                }
            }
            // Swiping it away is Not now, as in Cheffy.
            .sheet(isPresented: Binding(
                get: { step == .askingConsent },
                set: { if !$0 { scorer.declineConsent(key) } }
            )) {
                ScrollView {
                    AiConsentView(
                        onAllow: { scorer.allowConsent(key) },
                        onDecline: { scorer.declineConsent(key) }
                    )
                    .padding(24)
                }
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
                .background(Color.wispBackground)
            }
    }
}
