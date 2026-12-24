import Foundation
import Network
import UIKit

/// Holds the active account's `PlannerStore` outside any view: My Kitchen is rebuilt
/// on every tab change, and a pending save must survive that.
///
/// Does nothing until a screen asks for a store, or an earlier run left changes that
/// weren't sent, so it's safe to call from the app's account and scene changes while
/// the planner is off.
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
        var isOn: @MainActor () -> Bool = { FeatureFlags.mealPlannerEnabled }
        /// Did an earlier run leave changes that weren't sent?
        var hasUnsent: @MainActor (String) -> Bool = { _ in false }
        /// Calls back each time the phone is online again. Asked for once.
        var watchConnection: @MainActor (@escaping @MainActor () -> Void) -> Void = { _ in }
    }

    private let hooks: Hooks
    private var watchesConnection = false

    init(hooks: Hooks? = nil) {
        self.hooks = hooks ?? Hooks(
            makeStore: { PlannerStore(keypair: $0) },
            isSignedIn: { NostrKey.accounts().contains($0) },
            isWatchOnly: { $0.isWatchOnly },
            keepRunning: Self.backgroundTask,
            hasUnsent: { MealPlanUnsent.exists($0) },
            watchConnection: Self.watchConnection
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
        if !watchesConnection {
            watchesConnection = true
            hooks.watchConnection { [weak self] in self?.sendWaiting() }
        }
        return store
    }

    /// Call when the app starts and when the account changes. Sends what an earlier run
    /// couldn't, without waiting for the cook to open the planner. Another account's
    /// changes wait until it's active again.
    func sendUnsent(for keypair: Keypair) {
        guard hooks.isOn(), hooks.hasUnsent(keypair.pubkey), let store = store(for: keypair) else { return }
        Task { await store.sendUnsent() }
    }

    /// Every store that has something to save tries now.
    private func sendWaiting() {
        for store in stores where store.hasUnsaved { Task { await store.flush() } }
    }

    private var stores: [PlannerStore] { [active].compactMap { $0 } + parked.values }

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
        let stores = self.stores.filter(\.hasUnsaved)
        guard !stores.isEmpty else { return }
        let done = hooks.keepRunning()
        Task {
            for store in stores { await store.flush() }
            done()
        }
    }

    func appDidBecomeActive() {
        for store in parked.values { Task { await store.flush() } }
        guard let active else { return }
        Task { await active.resume() }
    }

    private static func watchConnection(_ isBack: @escaping @MainActor () -> Void) {
        let monitor = NWPathMonitor()
        Task { @MainActor in
            var wasOnline = true
            for await path in monitor {
                let isOnline = path.status == .satisfied
                if isOnline, !wasOnline { isBack() }
                wasOnline = isOnline
            }
        }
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
