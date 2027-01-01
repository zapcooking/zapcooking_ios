import UIKit

/// Imperative system share sheet.
///
/// `ShareLink` is unreliable inside the post overflow `.popover`: the row's
/// `simultaneousGesture` dismisses the popover on the same tap that the
/// `ShareLink` uses to present, tearing down the presenter before the share
/// sheet appears (so it looks like "share does nothing"). Presenting a
/// `UIActivityViewController` on the window's topmost view controller
/// decouples the sheet from the dismissing popover.
///
/// Mirrors `PhotoPickerService.topmostPresenter()` — the share sheet lives in
/// the same presentation chain as whatever sheet / fullScreenCover is up, and
/// is *not* anchored to a lazy feed row (so it sidesteps the lazy-row sheet
/// teardown that motivated `ComposePresenter`).
@MainActor
enum ShareSheetPresenter {
    /// Present the system share sheet for `url`. Call after dismissing any
    /// presenting popover — defer to the next runloop tick so the popover's
    /// dismissal has registered before we present on the VC beneath it.
    ///
    /// `message` goes along with the link, except when it's copied. `onClose` is called when
    /// the sheet was closed or one of its actions has ended. False when there was nothing to present it on.
    @discardableResult
    static func present(url: String, message: String = "", onClose: (() -> Void)? = nil) -> Bool {
        guard let presenter = topmostPresenter() else { return false }

        // Share as a `URL` when the string parses so iOS offers richer link
        // targets (Messages preview, Safari); fall back to text.
        var items: [Any] = [LinkItemSource(link: url)]
        if !message.isEmpty { items.append(MessageItemSource(message)) }
        let activityVC = UIActivityViewController(activityItems: items, applicationActivities: nil)
        if let onClose {
            activityVC.completionWithItemsHandler = { _, _, _, _ in onClose() }
        }

        // iPad requires a popover anchor or this crashes. We're decoupled from
        // the originating ellipsis button, so anchor centered on the presenter.
        if let pop = activityVC.popoverPresentationController {
            pop.sourceView = presenter.view
            pop.sourceRect = CGRect(x: presenter.view.bounds.midX,
                                    y: presenter.view.bounds.midY,
                                    width: 0, height: 0)
            pop.permittedArrowDirections = []
        }

        presenter.present(activityVC, animated: true)
        return true
    }

    /// Walk the key window's VC chain to the topmost presented controller,
    /// skipping any controller mid-dismissal (e.g. the popover we just closed).
    private static func topmostPresenter() -> UIViewController? {
        guard let scene = UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first(where: { $0.activationState == .foregroundActive })
              ?? UIApplication.shared.connectedScenes
                .compactMap({ $0 as? UIWindowScene })
                .first,
              let window = scene.windows.first(where: \.isKeyWindow)
              ?? scene.windows.first
        else { return nil }

        var top = window.rootViewController
        while let next = top?.presentedViewController, !next.isBeingDismissed {
            top = next
        }
        return top
    }
}

/// The link as a `URL` for every target except Copy, which gets plain text.
///
/// The sheet's Copy action stores whatever item type it is handed. Handed a
/// `URL` it writes a `public.url` pasteboard item with no string flavor, so
/// text-only readers (a text field that rejects URL items, the Simulator's
/// Mac pasteboard sync, `simctl pbpaste`) see an empty clipboard — "Copy did
/// nothing". Handing Copy the string puts the link on the clipboard as text.
final class LinkItemSource: NSObject, UIActivityItemSource {
    let link: String

    init(link: String) { self.link = link }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any {
        URL(string: link) ?? link
    }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
        if activityType == .copyToPasteboard { return link }
        return URL(string: link) ?? link
    }
}

/// The words that go along with a link. Copy leaves them out, so what's copied is only the link.
private final class MessageItemSource: NSObject, UIActivityItemSource {
    private let message: String

    init(_ message: String) { self.message = message }

    func activityViewControllerPlaceholderItem(_ activityViewController: UIActivityViewController) -> Any { message }

    func activityViewController(
        _ activityViewController: UIActivityViewController,
        itemForActivityType activityType: UIActivity.ActivityType?
    ) -> Any? {
        activityType == .copyToPasteboard ? nil : message
    }
}
