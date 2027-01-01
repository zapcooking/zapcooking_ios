import SwiftUI

/// What the app knows about the private part of a list. A copy saved by an older version of the
/// app doesn't say.
nonisolated enum ListPrivatePart: Codable, Hashable {
    /// The list's private entries are all there is.
    case readable
    /// The published text, which the app can't take entries from. Every new version of the list
    /// carries it on, exactly as it is.
    case unreadable(String)
}

/// Why a change to a people or note list wasn't made.
nonisolated enum ListEditRefusal: Equatable {
    /// The change touches the list's private part, which the app can't read.
    case privatePartUnreadable
    /// The app doesn't know what the published list holds, and couldn't find out.
    case notChecked

    var message: String {
        switch self {
        case .privatePartUnreadable:
            "This list has private entries Zap Cooking can't read. To keep them safe, you can't add or change private entries here. You can still add or remove public ones."
        case .notChecked:
            "We couldn't check the latest version of this list, so nothing was changed. Check your connection. If you use a signer app, open it and approve any requests. Then try again."
        }
    }
}

/// What the people and note lists need from relays. Tests put made-up relays here.
struct ListRelays {
    /// The events found. `allAnswered` is only worked out when `waitForAll` is true: it then
    /// says whether every relay asked finished its answer.
    var fetch: (_ relays: [String], _ filter: NostrFilter, _ waitForAll: Bool) async -> (events: [NostrEvent], allAnswered: Bool)
    var publish: (_ event: NostrEvent, _ relays: [String]) async -> Void

    static let live = ListRelays(
        fetch: { relays, filter, waitForAll in
            let asked = Set(relays.compactMap(RelayPool.wsURL).map(\.absoluteString)).count
            let found = await RelayPool.queryDetailed(
                relays: relays, filter: filter, timeout: 8, waitForAllRelays: waitForAll, eachRelayOnce: waitForAll
            )
            return (found.events, waitForAll && asked > 0 && found.relaysResponded >= asked)
        },
        publish: { event, relays in
            _ = await RelayPool.publish(event: event, to: relays, timeout: 6)
            await EventStore.shared.persist([event])
        }
    )
}

extension View {
    /// Tells the member why their change to a list wasn't made.
    func listEditRefusalAlert(_ refusal: Binding<ListEditRefusal?>) -> some View {
        alert(
            "List not changed",
            isPresented: Binding(get: { refusal.wrappedValue != nil }, set: { if !$0 { refusal.wrappedValue = nil } }),
            presenting: refusal.wrappedValue
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { refusal in
            Text(refusal.message)
        }
    }
}
