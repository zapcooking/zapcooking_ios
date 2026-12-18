import Observation
import StoreKit
import SwiftUI
import UIKit

/// "Is this the US App Store storefront?" — the region half of every Cook+
/// gate (Cheffy, Note Review, alt-text AI) and of the membership link.
///
/// On the US storefront an app may link to an outside purchase without an
/// entitlement, so the Cook+ features (sold on the web) are on there and a
/// non-member gets a link to web membership. Everywhere else the app
/// unlocks nothing it doesn't sell through IAP (Guideline 3.1.3(b)) and
/// links nowhere, so every Cook+ entry point is hidden — for members too.
///
/// **Fails closed.** `isUSStorefront` starts `false` on every launch and
/// becomes `true` only when StoreKit answers `"USA"`. No answer yet, a nil
/// storefront, any other country code: not US. Nothing is persisted, so a
/// stale "US" can't outlive a storefront change. A late answer still counts
/// when it arrives, and `Storefront.updates` keeps the value current for the
/// rest of the session (a change to a non-US storefront turns the features
/// off mid-session).
///
/// Each gate takes `isUSStorefront: Bool? = nil`; nil reads
/// `CookPlusRegion.shared.isUSStorefront` (inside the body: a default
/// argument can't read main-actor state). Tests pass the value instead and
/// never touch StoreKit.
@Observable
@MainActor
final class CookPlusRegion {
    static let shared = CookPlusRegion()

    /// The only answer that turns Cook+ on. ISO 3166-1 alpha-3, as
    /// `Storefront.countryCode` reports it.
    nonisolated static let usCountryCode = "USA"

    private(set) var isUSStorefront = false

    @ObservationIgnored private var watchTask: Task<Void, Never>?
    @ObservationIgnored private var bridgeTask: Task<Void, Never>?

    init() {}

    /// Pure mapping, unit-tested: only an exact `"USA"` is the US.
    nonisolated static func isUS(countryCode: String?) -> Bool {
        countryCode == usCountryCode
    }

    /// Start following the real storefront. Idempotent; called once from
    /// `wispApp`.
    func start() {
        guard watchTask == nil else { return }
        // The updates stream exists before the first read, so a change that
        // lands while `Storefront.current` is resolving is buffered and
        // applied after it, never overwritten by it.
        let (updates, continuation) = AsyncStream<String?>.makeStream()
        bridgeTask = Task.detached(priority: .utility) {
            for await storefront in Storefront.updates {
                continuation.yield(storefront.countryCode)
            }
            continuation.finish()
        }
        watch(current: { await Storefront.current?.countryCode }, updates: updates)
    }

    /// The storefront-following loop with its sources injected: the first
    /// answer, then every update in order. Returns the task so a test can
    /// finish the stream and await it.
    @discardableResult
    func watch(
        current: @escaping @Sendable () async -> String?,
        updates: AsyncStream<String?>
    ) -> Task<Void, Never> {
        watchTask?.cancel()
        let task = Task { [weak self] in
            let first = await current()
            guard !Task.isCancelled else { return }
            self?.apply(countryCode: first)
            for await code in updates {
                guard !Task.isCancelled else { return }
                self?.apply(countryCode: code)
            }
        }
        watchTask = task
        return task
    }

    func apply(countryCode: String?) {
        let us = Self.isUS(countryCode: countryCode)
        if us != isUSStorefront { isUSStorefront = us }
    }
}

/// Gate for the alt-text editor's "Generate with AI" action: flag ∧ US
/// storefront. The signing-key half stays at the call site.
enum AltTextAiGate {
    @MainActor
    static func visible(
        flagEnabled: Bool = FeatureFlags.altTextAiEnabled,
        isUSStorefront: Bool? = nil
    ) -> Bool {
        flagEnabled && (isUSStorefront ?? CookPlusRegion.shared.isUSStorefront)
    }
}

/// The one "Get Cook+" button, shown under a non-member message only (the
/// Cheffy gate and its in-chat bubble, the Note Review gate, the alt-text
/// notice). Opens `zap.cooking/membership` in the external browser —
/// never an in-app web view — and carries no price. Renders nothing unless
/// `FeatureFlags.membershipLinkoutEnabled` is on AND the storefront is US.
struct CookPlusMembershipLink: View {
    nonisolated static let url = URL(string: "https://zap.cooking/membership")!
    nonisolated static let title = "Get Cook+"

    @MainActor
    static func visible(
        linkoutEnabled: Bool = FeatureFlags.membershipLinkoutEnabled,
        isUSStorefront: Bool? = nil
    ) -> Bool {
        linkoutEnabled && (isUSStorefront ?? CookPlusRegion.shared.isUSStorefront)
    }

    var body: some View {
        if Self.visible() {
            Button(Self.title) {
                UIApplication.shared.open(Self.url)
            }
            .buttonStyle(.borderedProminent)
            .tint(Color.wispPrimary)
            .accessibilityIdentifier("cook-plus-membership-link")
        }
    }
}
