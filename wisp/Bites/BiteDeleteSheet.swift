import SwiftUI

/// A sheet, because an alert closes on every tap and can't show that it's deleting.
struct BiteDeleteSheet: View {
    let delete: BiteDelete

    /// As tall as what it says. When that's more than the screen, it scrolls.
    @State private var height: CGFloat = 320

    private var done: Bool { delete.step == .partly }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(done ? BitesText.deleted : BitesText.deleteTitle)
                    .font(.title3.bold())
                    .accessibilityAddTraits(.isHeader)
                Text(done ? BitesText.deletedPartly : BitesText.deleteBody(others: delete.others))
                if let problem { Text(problem).fontWeight(.semibold) }
                buttons.padding(.top, 8)
            }
            .foregroundStyle(Color.wispOnSurface)
            .fixedSize(horizontal: false, vertical: true)
            .padding(20)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { height = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color.wispBackground)
        .presentationDetents([.height(height)])
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(delete.step == .deleting)
        .onChange(of: delete.step) {
            let news = done ? "\(BitesText.deleted) \(BitesText.deletedPartly)" : problem
            if let news { AccessibilityNotification.Announcement(news).post() }
        }
    }

    private var problem: String? {
        switch delete.step {
        case .notSigned: BitesText.notDeleted
        case .unconfirmed: BitesText.deleteUnconfirmed
        default: nil
        }
    }

    @ViewBuilder
    private var buttons: some View {
        VStack(spacing: 10) {
            if done {
                Button(action: delete.close) { label(BitesText.ok) }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.wispPrimary)
            } else {
                Button(role: .destructive, action: delete.confirm) {
                    HStack(spacing: 10) {
                        if delete.step == .looking || delete.step == .deleting { ProgressView() }
                        Text(deleteLabel)
                    }
                    .fontWeight(.semibold)
                    .frame(maxWidth: .infinity, minHeight: 34)
                }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(delete.step == .looking || delete.step == .deleting)
                .accessibilityIdentifier("bite-delete")
                Button(action: delete.close) { label(BitesText.cancel) }
                    .buttonStyle(.bordered)
                    .tint(Color.wispOnSurface)
                    .disabled(delete.step == .deleting)
            }
        }
    }

    private var deleteLabel: String {
        switch delete.step {
        case .deleting: BitesText.deleting
        case .unconfirmed: BitesText.tryAgain
        default: BitesText.delete
        }
    }

    private func label(_ title: String) -> some View {
        Text(title).fontWeight(.semibold).frame(maxWidth: .infinity, minHeight: 34)
    }
}

extension View {
    /// For the app's root: a card that opens it can leave the screen while it's up.
    func biteDeleteSheet() -> some View { modifier(BiteDeletePresenter()) }
}

private struct BiteDeletePresenter: ViewModifier {
    func body(content: Content) -> some View {
        let delete = BiteDelete.shared
        // Read here, so this view follows it.
        let isOpen = delete.isOpen
        content.sheet(isPresented: Binding { isOpen } set: { if !$0 { delete.close() } }) { BiteDeleteSheet(delete: delete) }
    }
}
