import Foundation
import Observation

/// The question asked before logging out deletes meal plan changes that aren't saved.
/// Same steps, words and choices as the website's `signOutWarning.ts` and
/// `signOutCopy.ts`.
@Observable
@MainActor
final class UnsavedLogout: Identifiable {

    nonisolated enum Step: Equatable {
        case ask
        case saving
        /// Some still couldn't be saved.
        case failed
        /// Every change is saved now.
        case saved
        /// There's a kept copy, but it can't be opened.
        case unopened
    }

    /// The planner's side, replaceable in tests.
    struct Source {
        /// What logging out would delete right now.
        var left: @MainActor () -> PlannerSession.Unsent
        /// Tries every change once.
        var save: @MainActor () async -> Void
        /// Stops saving. Nothing more is sent or asked of the signer.
        var end: @MainActor () -> Void
        /// Weeks with unsaved changes. Read by the sheet, to notice when a save that was
        /// already running finishes.
        var waiting: @MainActor () -> Int

        static func live(_ keypair: Keypair, session: PlannerSession? = nil) -> Source {
            let session = session ?? .shared
            return Source(
                left: { session.unsent(keypair.pubkey) },
                save: { await session.saveAll(for: keypair) },
                end: { session.end(keypair.pubkey) },
                waiting: { session.unsavedWeeks(keypair.pubkey) }
            )
        }
    }

    private(set) var step: Step
    var waiting: Int { source.waiting() }

    @ObservationIgnored private let source: Source
    @ObservationIgnored private let logOut: @MainActor () -> Void
    @ObservationIgnored private var isOpen = true

    /// Nil when nothing is unsaved, so there's nothing extra to ask.
    init?(_ source: Source, logOut: @escaping @MainActor () -> Void) {
        switch source.left() {
        case .none: return nil
        case .unsaved: step = .ask
        case .unopened: step = .unopened
        }
        self.source = source
        self.logOut = logOut
    }

    /// Save the changes, then log out if none are left.
    func save() async {
        guard isOpen, step == .ask || step == .failed else { return }
        step = .saving
        await source.save()
        // Staying closes the question. The save carries on, and logs nobody out.
        guard isOpen else { return }
        switch source.left() {
        case .none: leave()
        case .unsaved: step = .failed
        case .unopened: step = .unopened
        }
    }

    /// Log out, whatever is left.
    func leave() {
        guard isOpen else { return }
        isOpen = false
        source.end()
        logOut()
    }

    func stay() { isOpen = false }

    /// A save that was already under way, or tried again by itself, may finish first.
    func recheck() {
        guard isOpen, step == .ask || step == .failed else { return }
        switch source.left() {
        case .none: step = .saved
        case .unsaved: break
        case .unopened: step = .unopened
        }
    }

    // MARK: - Words

    static let title = "Sign out?"
    static let staySignedIn = "Stay signed in"

    nonisolated static func text(_ step: Step) -> String {
        switch step {
        case .ask:
            "Some changes to your meal plan aren\u{2019}t saved yet. Signing out now deletes them from this device."
        case .saving:
            "Saving\u{2026} Keep Zap Cooking open."
        case .failed:
            "Some changes to your meal plan still aren\u{2019}t saved. Try again, or stay signed in and open My Kitchen to see why. Signing out now deletes them from this device."
        case .saved:
            "Your changes are saved."
        case .unopened:
            "Some unsaved changes on this device couldn\u{2019}t be opened. Signing out deletes them."
        }
    }

    /// The button that saves, or nil when there's nothing to save.
    nonisolated static func saveButton(_ step: Step) -> String? {
        switch step {
        case .ask: "Save and sign out"
        case .failed: "Try again"
        case .saving, .saved, .unopened: nil
        }
    }

    /// The button that logs out, whatever is left.
    nonisolated static func leaveButton(_ step: Step) -> String {
        step == .saved ? "Sign out" : "Delete and sign out"
    }
}
