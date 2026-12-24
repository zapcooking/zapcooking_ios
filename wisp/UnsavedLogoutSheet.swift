import SwiftUI

/// Shown in place of the logout alert when meal plan changes aren't saved. A sheet,
/// because an alert closes on every tap and can't show that it's saving.
struct UnsavedLogoutSheet: View {
    let question: UnsavedLogout
    /// What the logout alert says: backing up the key, the wallet phrase and messages.
    let reminders: String
    let onStay: () -> Void

    /// The buttons move when the step changes. For a moment after that, the one that
    /// deletes takes no taps, so a second tap meant for "Save" can't delete anything.
    @State private var settledStep: UnsavedLogout.Step?
    /// As tall as what it says, so every choice is on screen without scrolling. When that's
    /// more than the screen, it scrolls.
    @State private var contentHeight: CGFloat = 420
    private static let settleTime: Duration = .milliseconds(600)

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text(UnsavedLogout.title)
                    .font(PlannerFont.title)
                    .foregroundStyle(Color.wispOnSurface)
                    .accessibilityAddTraits(.isHeader)
                HStack(spacing: 10) {
                    if question.step == .saving { ProgressView().tint(Color.wispPrimary) }
                    Text(UnsavedLogout.text(question.step))
                        .foregroundStyle(Color.wispOnSurface)
                        .accessibilityIdentifier("unsaved-logout-text")
                }
                Text(reminders)
                    .foregroundStyle(Color.wispOnSurfaceVariant)
                    .accessibilityIdentifier("unsaved-logout-reminders")
                buttons.padding(.top, 8)
            }
            .font(PlannerFont.body)
            .fixedSize(horizontal: false, vertical: true)
            .padding(20)
            .frame(maxWidth: 640, alignment: .leading)
            .frame(maxWidth: .infinity)
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
        }
        .scrollBounceBehavior(.basedOnSize)
        .background(Color.wispBackground)
        .presentationDetents([.height(contentHeight)])
        .presentationDragIndicator(.visible)
        .task(id: question.step) {
            let step = question.step
            guard (try? await Task.sleep(for: Self.settleTime)) != nil else { return }
            settledStep = step
        }
        .onChange(of: question.step) { _, step in
            AccessibilityNotification.Announcement(UnsavedLogout.text(step)).post()
        }
        .onChange(of: question.waiting) { question.recheck() }
    }

    private var buttons: some View {
        VStack(spacing: 10) {
            if let save = UnsavedLogout.saveButton(question.step) {
                Button { Task { await question.save() } } label: { label(save) }
                    .buttonStyle(.borderedProminent)
                    .tint(Color.wispPrimary)
                    .accessibilityIdentifier("unsaved-logout-save")
            }
            Button(action: onStay) { label(UnsavedLogout.staySignedIn) }
                .buttonStyle(.bordered)
                .tint(Color.wispOnSurface)
                .accessibilityIdentifier("unsaved-logout-stay")
            Button(role: .destructive, action: question.leave) { label(UnsavedLogout.leaveButton(question.step)) }
                .buttonStyle(.bordered)
                .tint(.red)
                .disabled(settledStep != question.step)
                .accessibilityIdentifier("unsaved-logout-leave")
        }
    }

    private func label(_ title: String) -> some View {
        Text(title).font(PlannerFont.title).frame(maxWidth: .infinity, minHeight: 34)
    }
}
