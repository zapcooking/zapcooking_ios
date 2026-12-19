import Foundation
import UIKit

/// Holds the active account's `PlannerStore` outside any view: My Kitchen is rebuilt
/// on every tab change, and a pending save must survive that.
///
/// Does nothing until a screen asks for a store, so it's safe to call from the app's
/// account and scene changes while the planner is off.
@MainActor
final class PlannerSession {

    static let shared = PlannerSession()

    private(set) var active: PlannerStore?
    /// Stores of other accounts on this device that still have something to save. A
    /// failed save stays here, so it's still there after switching back.
    private(set) var parked: [String: PlannerStore] = [:]

    /// The app's side, replaceable in tests.
    struct Hooks {
        var makeStore: @MainActor (Keypair) -> PlannerStore
        var isSignedIn: @MainActor (String) -> Bool
        var isWatchOnly: @MainActor (Keypair) -> Bool
        /// Keeps the app running for a moment in the background. Returns what ends it.
        var keepRunning: @MainActor () -> @MainActor () -> Void
    }

    private let hooks: Hooks

    init(hooks: Hooks? = nil) {
        self.hooks = hooks ?? Hooks(
            makeStore: { PlannerStore(keypair: $0) },
            isSignedIn: { NostrKey.accounts().contains($0) },
            isWatchOnly: { $0.isWatchOnly },
            keepRunning: Self.backgroundTask
        )
    }

    /// The store for the active account. Nil for a watch-only one, which can't
    /// unlock a plan.
    func store(for keypair: Keypair) -> PlannerStore? {
        accountChanged(to: keypair.pubkey)
        guard !hooks.isWatchOnly(keypair) else { return nil }
        if let active { return active }
        let store = parked.removeValue(forKey: keypair.pubkey) ?? hooks.makeStore(keypair)
        active = store
        return store
    }

    /// Call when the active account changes, or with nil on sign-out. An account
    /// still on this device gets one try to finish saving. One that was signed out
    /// or removed doesn't.
    func accountChanged(to pubkey: String?) {
        for (key, store) in parked where !hooks.isSignedIn(key) {
            store.end()
            parked[key] = nil
        }
        guard let store = active, store.pubkey != pubkey else { return }
        active = nil
        store.cheffy?.close()
        guard pubkey != nil, hooks.isSignedIn(store.pubkey) else {
            store.end()
            return
        }
        guard store.hasUnsaved else { return }
        parked[store.pubkey] = store
        Task {
            await store.flush()
            if !store.hasUnsaved, parked[store.pubkey] === store { parked[store.pubkey] = nil }
        }
    }

    /// iOS suspends the app soon after this, so save now instead of after the delay.
    func appDidEnterBackground() {
        let stores = ([active].compactMap { $0 } + parked.values).filter(\.hasUnsaved)
        guard !stores.isEmpty else { return }
        let done = hooks.keepRunning()
        Task {
            for store in stores { await store.flush() }
            done()
        }
    }

    func appDidBecomeActive() {
        guard let active else { return }
        Task { await active.resume() }
    }

    private static func backgroundTask() -> @MainActor () -> Void {
        final class Assertion {
            var id = UIBackgroundTaskIdentifier.invalid
            func end() {
                guard id != .invalid else { return }
                UIApplication.shared.endBackgroundTask(id)
                id = .invalid
            }
        }
        let assertion = Assertion()
        assertion.id = UIApplication.shared.beginBackgroundTask(withName: "Save meal plan") { assertion.end() }
        return { assertion.end() }
    }
}
