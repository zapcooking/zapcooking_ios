import SwiftUI

/// Offers to move the message inbox off the relay that closed. Shown on Messages.
struct InboxNotice: View {
    let notice: InboxMover.Notice
    let onMove: () -> Void
    let onHide: () -> Void

    var body: some View {
        if notice != .hidden {
            VStack(alignment: .leading, spacing: 8) {
                switch notice {
                case .hidden:
                    EmptyView()
                case .offer(let others, let problem):
                    Text(others ? "One of your message inboxes has closed" : "Your message inbox has closed")
                        .font(.headline)
                    Text("auth.nostr1.com has shut down, so private messages sent there won't reach you. Move to the Zap Cooking inbox to keep getting them. Your messages stay encrypted, so Zap Cooking can't read them.")
                        .font(.subheadline)
                    if others {
                        Text("Your other inboxes stay as they are.").font(.subheadline)
                    }
                    if let problem {
                        Text(problem.text).font(.subheadline).foregroundStyle(.red)
                    }
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: 16) { buttons(problem) }
                        VStack(alignment: .leading, spacing: 8) { buttons(problem) }
                    }
                case .moving:
                    HStack(spacing: 12) {
                        ProgressView()
                        Text("Moving your inbox…").font(.subheadline)
                    }
                case .moved:
                    HStack {
                        Text("Your inbox has moved.").font(.subheadline)
                        Spacer()
                        Button("Done", action: onHide).foregroundStyle(Color.wispPrimary).frame(minHeight: 44)
                    }
                }
            }
            .foregroundStyle(Color.wispOnSurface)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
            .background(Color.wispSurface, in: RoundedRectangle(cornerRadius: 12))
            .padding(.horizontal, 16)
            .padding(.vertical, 12)
            .accessibilityElement(children: .contain)
        }
    }

    @ViewBuilder
    private func buttons(_ problem: InboxMover.Problem?) -> some View {
        Button(problem == nil ? "Move my inbox" : "Try again", action: onMove)
            .foregroundStyle(.white)
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .tint(Color.wispPrimary)
        Button("Not now", action: onHide)
            .foregroundStyle(Color.wispPrimary)
            .frame(minHeight: 44)
    }
}

private extension InboxMover.Problem {
    var text: String {
        switch self {
        case .listUnknown:
            "We couldn't load your current inbox settings, so nothing was changed. Check your connection and try again."
        case .relayFailed:
            "We couldn't check the new inbox, so nothing was changed. Try again in a few minutes. If your signer app asks you to log in, approve it."
        case .notSigned:
            "Your new inbox setting wasn't approved, so nothing was changed. Try again and approve it."
        case .notSaved:
            "We couldn't confirm that your new inbox setting was saved. Try again."
        }
    }
}
