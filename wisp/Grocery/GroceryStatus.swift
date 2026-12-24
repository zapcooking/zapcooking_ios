import Foundation

/// Why the cook's changes to a list aren't saved.
nonisolated enum GroceryNotSaved: Equatable {
    /// A newer version couldn't be unlocked.
    case locked
    /// Too few relays answered, or none took the save.
    case unconfirmed
    /// The signer refused, or couldn't be reached.
    case refused
    /// It changed somewhere else twice while this was saving.
    case changed
    /// It was deleted somewhere else. The cook has to choose: `keepDeleted` or `removeDeleted`.
    case deleted
}

/// Why nothing was deleted, or may not have been.
nonisolated enum GroceryNotDeleted: Equatable {
    /// It was changed somewhere else since the version the cook confirmed deleting.
    case changed
    /// A newer version couldn't be unlocked.
    case locked
    /// Too few relays answered.
    case unchecked
    /// The signer refused, or couldn't be reached.
    case refused
    /// It was sent, but no relay said it took it.
    case unconfirmed
}

/// What to say about a list's last save.
nonisolated struct GroceryNotice: Equatable {
    var why: GroceryNotSaved?
    /// It changed during the save, so the signer is asked about it again.
    var signingAgain = false
    /// Names of items removed here that the save kept: they were changed somewhere else.
    var kept: [String] = []
}

/// A delete that stopped. The list is still there.
nonisolated struct GroceryDeleteStopped: Equatable {
    let listId: String
    /// Its name now, which may have been changed somewhere else.
    let title: String
    let why: GroceryNotDeleted
}

/// A list whose newest version can't be unlocked or read. It can't be edited, renamed or
/// deleted, and an older version is never shown in its place.
nonisolated struct GroceryLockedList: Equatable, Identifiable {
    let id: String
    let date: Int
}

/// What the Grocery tab shows.
nonisolated enum GroceryTabState: Equatable {
    case loading
    /// Enough relays confirmed there are none. The only state that may say so.
    case empty
    /// Nothing found, but some may exist.
    case notLoaded
    /// `incomplete`: the last read wasn't, so some may be missing or out of date.
    case lists(incomplete: Bool)
}
