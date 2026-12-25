import SwiftUI

/// Which ways the app may turn. The Info.plist says so for the whole app, and a screen can ask to
/// stay upright while it's open. An iPad with resizable windows may not follow that.
@MainActor
enum ScreenTurn {
    private(set) static var staysUpright = false

    static func allowed(isPad: Bool, staysUpright: Bool) -> UIInterfaceOrientationMask {
        if staysUpright { return .portrait }
        // As in the Info.plist.
        return isPad ? .all : .allButUpsideDown
    }

    /// Turns a phone that is on its side back up at once. Afterwards the app follows the phone again.
    static func keepUpright(_ upright: Bool) {
        guard staysUpright != upright else { return }
        staysUpright = upright
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                var screen = window.rootViewController
                while let now = screen {
                    now.setNeedsUpdateOfSupportedInterfaceOrientations()
                    screen = now.presentedViewController
                }
            }
            if upright { scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in } }
        }
    }
}

/// Only here because the system asks an app delegate which ways the app may turn.
final class WispAppDelegate: NSObject, UIApplicationDelegate {
    func application(_: UIApplication, supportedInterfaceOrientationsFor _: UIWindow?) -> UIInterfaceOrientationMask {
        ScreenTurn.allowed(isPad: UIDevice.current.userInterfaceIdiom == .pad, staysUpright: ScreenTurn.staysUpright)
    }
}
