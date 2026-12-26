import SwiftUI

/// The Bite being posted, over whichever screen its cook is on.
struct BitePostingStrip: View {
    /// Nil in the post composer: it can't open a clip, and the strip behind it speaks for both.
    let open: ((VideoRoute) -> Void)?
    private let posting: BitePosting
    @Environment(\.verticalSizeClass) private var height
    /// In the composer with the phone on its side, the keyboard leaves room for two lines.
    private var isLow: Bool { open == nil && height == .compact }
    private var largest: DynamicTypeSize { isLow ? .xxxLarge : open == nil ? .accessibility1 : .accessibility5 }

    init(_ posting: BitePosting? = nil, open: ((VideoRoute) -> Void)?) {
        self.posting = posting ?? .shared
        self.open = open
    }

    var body: some View {
        if let text = BitesText.text(posting.phase) {
            // Above each other when the text is large.
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) { content(text) }
                if isLow {
                    HStack(spacing: 4) { Text(text); buttons }
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(text).padding(.trailing, 8)
                        ViewThatFits(in: .horizontal) {
                            HStack(spacing: 4) { buttons }
                            // At the largest sizes they don't fit next to each other either.
                            VStack(alignment: .leading, spacing: 0) { buttons }
                        }
                    }
                    .padding(.vertical, 8)
                }
            }
            // In the composer the keyboard leaves little room. The text keeps all its lines, and what
            // is being written gives way. A limit on its size keeps the longest message on screen.
            .fixedSize(horizontal: false, vertical: true)
            .dynamicTypeSize(...largest)
            .font(.subheadline.monospacedDigit())
            .foregroundStyle(Color.wispOnSurface)
            .padding(.leading, 16)
            .padding(.trailing, 8)
            .background(Color.wispSurface, in: RoundedRectangle(cornerRadius: 22))
            .shadow(color: .black.opacity(0.3), radius: 8, y: 4)
            .padding(.horizontal, 12)
            // Under the buttons at the top of Bites.
            .padding(.top, open == nil ? 8 : 76)
            .padding(.bottom, open == nil ? 8 : 0)
            .accessibilityElement(children: .contain)
            // Not every percent.
            .onChange(of: step, initial: true) {
                if open != nil { AccessibilityNotification.Announcement(text).post() }
            }
        }
    }

    private var step: Int {
        switch posting.phase {
        case .idle: 0
        case .uploading, .publishing: 1
        case .live: 2
        case .failed: 3
        }
    }

    @ViewBuilder
    private func content(_ text: String) -> some View {
        Text(text).lineLimit(1)
        buttons
    }

    @ViewBuilder
    private var buttons: some View {
        switch posting.phase {
        case .idle, .publishing: Color.clear.frame(width: 8, height: 44)
        case .uploading: button(BitesText.cancel) { posting.cancel() }
        case .live(let event, _):
            let relays = BiteDeletion.confirm
            if let open {
                button(BitesText.viewBite) {
                    posting.release()
                    open(VideoRoute(kind: event.kind, author: event.pubkey, dTag: BiteRules.dTag(of: event), relayHints: relays))
                }
            }
            if let url = BitesList.shareUrl(Bite(id: event.id, event: event, relays: relays)) {
                button(BitesText.share) { ShareSheetPresenter.present(url: url.absoluteString, message: BitesList.title(event)) }
            }
            close
        case .failed(let why):
            if why.canTryAgain { button(BitesText.tryAgain) { posting.tryAgain() } }
            close
        }
    }

    private func button(_ name: String, _ act: @escaping () -> Void) -> some View {
        Button(action: act) { Text(name).fontWeight(.semibold).padding(.horizontal, 8).frame(minHeight: 44).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .foregroundStyle(Color.wispPrimary)
    }

    /// The draft of one that failed stays, behind the camera button.
    private var close: some View {
        Button { posting.release() } label: { Image(systemName: "xmark").frame(width: 44, height: 44).contentShape(Rectangle()) }
            .buttonStyle(.plain)
            .accessibilityLabel(BitesText.close)
    }
}

extension BitePosting.Failure {
    /// Not when the same video would be refused again.
    var canTryAgain: Bool {
        switch self {
        case .upload(let problem): problem == nil || problem == .notTaken
        case .signing, .publishing: true
        }
    }
}

/// The words for posting a Bite. All of it needs Seth's yes in a test build.
extension BitesText {
    static let stillPosting = "Your last Bite is still posting."
    static let viewBite = "View Bite"
    static let logout = "You have a Bite that isn't posted. Logging out deletes it from this phone."

    /// Nil when there's nothing to say.
    static func text(_ phase: BitePosting.Phase) -> String? {
        switch phase {
        case .idle: nil
        case .uploading(let part): "Posting your Bite... \(Int(part * 100))%"
        case .publishing: "Posting your Bite... 100%"
        case .live: "Your Bite is live."
        case .failed(.upload(let problem?)): text(problem)
        case .failed(.upload(nil)): "Your video didn't upload. Try again."
        case .failed(.publishing): "Your video is uploaded, but your Bite wasn't published. Try again."
        case .failed(.signing): "Your Bite wasn't posted. Try again."
        }
    }
}
