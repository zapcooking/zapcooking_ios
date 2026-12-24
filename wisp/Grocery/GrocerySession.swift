import Foundation
import UIKit

/// Holds the active account's `GroceryStore` outside any view: My Kitchen is rebuilt on
/// every tab change, and a pending save must survive that. Same rules as `PlannerSession`.
///
/// Does nothing until a screen asks for a store, and never makes one while grocery lists
/// are switched off, so it's safe to call from the app's account and scene changes.
@MainActor
final class GrocerySession {

    static let shared = GrocerySession()

    private(set) var active: GroceryStore?
    /// Stores of other accounts on this device that still have something to save. A
    /// failed save stays here, so it's still there after switching back.
    private(set) var parked: [String: GroceryStore] = [:]

    /// The app's side, replaceable in tests.
    struct Hooks {
        var isOn: @MainActor () -> Bool
        var makeStore: @MainActor (Keypair) -> GroceryStore
        var isSignedIn: @MainActor (String) -> Bool
        var isWatchOnly: @MainActor (Keypair) -> Bool
        /// Keeps the app running for a moment in the background. Returns what ends it.
        var keepRunning: @MainActor () -> @MainActor () -> Void
    }

    private let hooks: Hooks

    init(hooks: Hooks? = nil) {
        self.hooks = hooks ?? Hooks(
            isOn: { FeatureFlags.groceryListsEnabled },
            makeStore: { GroceryStore(keypair: $0) },
            isSignedIn: { NostrKey.accounts().contains($0) },
            isWatchOnly: { $0.isWatchOnly },
            keepRunning: Self.backgroundTask
        )
    }

    /// The store for the active account. Nil while grocery lists are off, and for a
    /// watch-only account, which can't unlock a list.
    func store(for keypair: Keypair) -> GroceryStore? {
        accountChanged(to: keypair.pubkey)
        guard hooks.isOn(), !hooks.isWatchOnly(keypair) else { return nil }
        if let active { return active }
        let store = parked.removeValue(forKey: keypair.pubkey) ?? hooks.makeStore(keypair)
        active = store
        return store
    }

    /// Call when the active account changes, or with nil on sign-out. An account still on
    /// this device gets one try to finish saving. One that was signed out or removed doesn't.
    func accountChanged(to pubkey: String?) {
        for (key, store) in parked where !hooks.isSignedIn(key) {
            store.end()
            parked[key] = nil
        }
        guard let store = active, store.pubkey != pubkey else { return }
        active = nil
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
        assertion.id = UIApplication.shared.beginBackgroundTask(withName: "Save grocery lists") { assertion.end() }
        return { assertion.end() }
    }
}
