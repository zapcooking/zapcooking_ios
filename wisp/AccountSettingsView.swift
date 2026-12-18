import SwiftUI

/// Drawer → Settings → Account. Its own screen, first under Settings, so
/// account deletion is easy to find (Guideline 5.1.1(v)) rather than a
/// section under the policy links in About.
///
/// The Privacy card withdraws AI data-sharing consent (Guideline 5.1.2(i),
/// `AiConsent`). It shows on the US storefront, where the AI features exist,
/// or whenever this account has consent stored, so consent given can
/// always be taken back.
struct AccountSettingsView: View {
    let account: Account
    var consent = AiConsentStore()
    @State private var consentStored = false
    @State private var consentGranted = false

    struct Account {
        let keypair: Keypair
        let walletStore: WalletStore?
        /// After deletion: the account the app switched to, or nil when the
        /// device was wiped and the app should return to the splash.
        let onDeleted: (Keypair?) -> Void
    }

    @Environment(\.theme) private var theme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                SettingsCardSection(title: "Account") {
                    NavigationLink {
                        DeleteAccountView(
                            keypair: account.keypair,
                            walletStore: account.walletStore,
                            onDeleted: account.onDeleted
                        )
                    } label: {
                        HStack {
                            Text("Delete Account")
                                .font(.system(size: 15))
                                .foregroundStyle(.red)
                            Spacer()
                            Image(systemName: "chevron.right")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(theme.palette.onSurfaceVariant)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("account-delete-account")
                }

                if Self.privacyCardVisible(
                    isUSStorefront: CookPlusRegion.shared.isUSStorefront,
                    hasStoredConsent: consentStored
                ) {
                    privacyCard
                }

                Spacer(minLength: 40)
            }
            .padding(20)
        }
        .background(theme.palette.background.ignoresSafeArea())
        .navigationTitle("Account")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            consentStored = consent.hasStoredConsent(pubkey: account.keypair.pubkey)
            consentGranted = consent.isGranted(pubkey: account.keypair.pubkey)
        }
    }

    nonisolated static func privacyCardVisible(isUSStorefront: Bool, hasStoredConsent: Bool) -> Bool {
        isUSStorefront || hasStoredConsent
    }

    private var privacyCard: some View {
        SettingsCardSection(title: AiConsent.settingsSectionTitle) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text(AiConsent.settingsRowTitle)
                        .font(.system(size: 15))
                        .foregroundStyle(theme.palette.onSurface)
                    Spacer()
                    Text(consentGranted ? AiConsent.settingsAllowed : AiConsent.settingsNotAllowed)
                        .font(.system(size: 15))
                        .foregroundStyle(theme.palette.onSurfaceVariant)
                        .accessibilityIdentifier("account-ai-consent-state")
                }
                Text(AiConsent.settingsExplainer)
                    .font(.caption)
                    .foregroundStyle(theme.palette.onSurfaceVariant)
                    .fixedSize(horizontal: false, vertical: true)
                HStack(spacing: 16) {
                    if consentStored {
                        Button(AiConsent.settingsWithdrawTitle) {
                            consent.withdraw(pubkey: account.keypair.pubkey)
                            consentStored = false
                            consentGranted = false
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("account-ai-consent-withdraw")
                    }
                    Button(AiConsent.privacyPolicyTitle) {
                        UIApplication.shared.open(AiConsent.privacyPolicyURL)
                    }
                    .font(.system(size: 15))
                    .tint(Color.wispPrimary)
                    .accessibilityIdentifier("account-ai-consent-privacy-policy")
                }
            }
        }
    }
}
