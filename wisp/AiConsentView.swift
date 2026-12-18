import SwiftUI

/// The AI data-sharing consent prompt (Guideline 5.1.2(i), see `AiConsent`).
/// One view, three hosts: a sheet over Cheffy chat, and a step inside the
/// Note Review sheet and the alt-text editor (both already sheets, so no
/// sheet-on-a-sheet). Allow and Not now are the only ways forward; the
/// Privacy Policy opens in Safari.
struct AiConsentView: View {
    let onAllow: () -> Void
    let onDecline: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 10) {
                CheffyIcon(size: 36, expression: .neutral)
                Text(AiConsent.title)
                    .font(AppFont.titleMedium)
                    .foregroundStyle(Color.wispOnSurface)
                    .accessibilityAddTraits(.isHeader)
            }
            Text(AiConsent.body)
                .font(AppFont.bodyMedium)
                .foregroundStyle(Color.wispOnSurface)
                .fixedSize(horizontal: false, vertical: true)
            Button(AiConsent.privacyPolicyTitle) {
                UIApplication.shared.open(AiConsent.privacyPolicyURL)
            }
            .font(AppFont.bodyMedium)
            .tint(Color.wispPrimary)
            .accessibilityIdentifier("ai-consent-privacy-policy")
            HStack(spacing: 12) {
                Button(AiConsent.declineTitle, action: onDecline)
                    .buttonStyle(.bordered)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("ai-consent-decline")
                Button(AiConsent.allowTitle, action: onAllow)
                    .buttonStyle(.borderedProminent)
                    .tint(Color.wispPrimary)
                    .frame(maxWidth: .infinity)
                    .accessibilityIdentifier("ai-consent-allow")
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityIdentifier("ai-consent")
    }
}
