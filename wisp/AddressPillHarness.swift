#if DEBUG
import SwiftUI

/// `-AddressPillHarness`: note text holding the three things spelled
/// `name@domain.tld`. Only the Lightning address gets a pill. The lookups are
/// answered up front, so nothing here touches the network.
struct AddressPillHarness: View {
    static let handle = "vokyk@wordswithzaps.top"
    static let email = "hello@example.com"
    static let lightning = "chef@sats.zap.cooking"

    init() {
        let directory = LightningAddressDirectory.shared
        directory.store(.notPayable, for: Self.handle)
        directory.store(.notPayable, for: Self.email)
        directory.store(.payable, for: Self.lightning)
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 24) {
                note("You’re already whitelisted!\n\nYour NIP-05 handle is:\n\n\(Self.handle)")
                note("Questions? Email \(Self.email) and we’ll get back to you.")
                note("Liked the recipe? Tips go to:\n\n\(Self.lightning)")
            }
            .padding(16)
        }
        .background(Color.wispBackground.ignoresSafeArea())
        .preferredColorScheme(.dark)
    }

    private func note(_ text: String) -> some View {
        RichContentView(content: text, tags: [], profiles: [:])
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(12)
            .background(Color.wispSurfaceVariant.opacity(0.4), in: RoundedRectangle(cornerRadius: 12))
    }
}
#endif
