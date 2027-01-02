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
    enum Change { case create, edit, delete }
    /// Encrypting or signing it didn't work, or the member said no in their signer app.
    case notSigned(Change)
    /// The change touches the list's private part, which the app can't read.
    case privatePartUnreadable
    /// The app doesn't know what the published list holds, and couldn't find out.
    case notChecked

    var title: String {
        switch self {
        case .notSigned(.create): "List not created"
        case .notSigned(.delete): "List not deleted"
        default: "List not changed"
        }
    }

    var message: String {
        switch self {
        case .notSigned:
            "This wasn't signed, so nothing was changed. If you use a signer app, open it and approve the request. Then try again."
        case .privatePartUnreadable:
            "This list has private entries Zap Cooking can't read. To keep them safe, you can't add or change private entries here. You can still add or remove public ones."
        case .notChecked:
            "We couldn't check the latest version of this list, so nothing was changed. Check your connection. If you use a signer app, open it and approve any requests. Then try again."
        }
    }
}

/// What a member reads about their changes that aren't on a relay, in one place.
nonisolated enum ListChangesText {
    static let waiting = "Not on your relays yet. We'll try again when you open the app."
    static func overruledTitle(_ name: String, isDeleted: Bool) -> String {
        "\u{201C}\(name)\u{201D} \(isDeleted ? "was deleted" : "changed") on another device"
    }
    static func overruled(isDeleted: Bool) -> String { isDeleted ? overruledByDeletion : overruledByChange }
    private static let overruledByDeletion = "Changes you made here weren't saved, because this list was deleted on another device."
    private static let overruledByChange = "Changes you made here weren't saved, because this list was changed on another device. You're now seeing the latest version. Make your changes again if you still need them."
}

/// What the people and note lists need from relays. Tests put made-up relays here.
struct ListRelays {
    /// The events found. `allAnswered` is only worked out when `waitForAll` is true: it then
    /// says whether every relay asked finished its answer. `anyAnswered`: whether at least one did.
    var fetch: (_ relays: [String], _ filter: NostrFilter, _ waitForAll: Bool) async -> (events: [NostrEvent], allAnswered: Bool, anyAnswered: Bool)
    /// Whether a relay accepted it.
    var publish: (_ event: NostrEvent, _ relays: [String]) async -> Bool
    /// Whether the account is still on this phone.
    var isLoggedIn: (_ pubkey: String) -> Bool = { _ in true }

    static let live = ListRelays(
        fetch: { relays, filter, waitForAll in
            let asked = Set(relays.compactMap(RelayPool.wsURL).map(\.absoluteString)).count
            let found = await RelayPool.queryDetailed(
                relays: relays, filter: filter, timeout: 8, waitForAllRelays: waitForAll, eachRelayOnce: waitForAll
            )
            return (found.events, waitForAll && asked > 0 && found.relaysResponded >= asked, found.relaysResponded > 0)
        },
        publish: { event, relays in
            guard await !RelayPool.publish(event: event, to: relays, timeout: 6).isEmpty else { return false }
            await EventStore.shared.persist([event])
            return true
        },
        isLoggedIn: { NostrKey.accounts().contains($0) }
    )
}

extension View {
    /// Tells the member why their change to a list wasn't made.
    func listEditRefusalAlert(_ refusal: Binding<ListEditRefusal?>) -> some View {
        alert(
            refusal.wrappedValue?.title ?? "",
            isPresented: Binding(get: { refusal.wrappedValue != nil }, set: { if !$0 { refusal.wrappedValue = nil } }),
            presenting: refusal.wrappedValue
        ) { _ in
            Button("OK", role: .cancel) {}
        } message: { refusal in
            Text(refusal.message)
        }
    }

    /// Tells the member once that another device's version replaced their change.
    func listOverruledAlert(_ changes: ListChanges) -> some View {
        let list = changes.overruled
        return alert(
            list.map { ListChangesText.overruledTitle($0.name, isDeleted: $0.isDeleted) } ?? "",
            isPresented: Binding(get: { changes.overruled != nil }, set: { _ in }),
            presenting: list
        ) { list in
            Button("OK", role: .cancel) { changes.overruledWasRead(list.dTag) }
        } message: { list in
            Text(ListChangesText.overruled(isDeleted: list.isDeleted))
        }
    }
}

/// Under a list's name while a change to it is only on this phone.
struct ListWaitingLine: View {
    let changes: ListChanges
    let dTag: String

    var body: some View {
        if changes.isWaiting(dTag) {
            Text(ListChangesText.waiting)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityIdentifier("list-waiting")
        }
    }
}
