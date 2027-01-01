import Foundation
@testable import wisp

/// For tests that bind their own account to the shared mute and report stores.
/// The app hosting the tests signs in to its saved account shortly after
/// launch and binds the same stores. Landing in the middle of a test, that
/// would drop the test's reports, or save its blocks to the app's account.
@MainActor
func waitForAppSafetyState() async {
    if NostrKey.load() != nil {
        for _ in 0..<500 where SafetyPreferences.shared.activePubkey == nil {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }
}

/// Call after binding: a filter rebuild that started before could otherwise
/// still replace the filter's state.
@MainActor
func finishFilterRebuilds() async {
    for _ in 0..<3 { await SafetyFilter.shared.rebuildSnapshot() }
}
