import Observation

/// One visit to Room info: leaving the group, and what's left if that fails. The screen owns it,
/// because `GroupRoomViewModel` is made again whenever `MessagesView` redraws.
@Observable
@MainActor
final class GroupLeaving {
    private(set) var isBusy = false
    /// The last try to leave failed. Room info then shows an error and offers `removeFromList`.
    private(set) var failed = false

    /// True once the group is gone.
    func leave(_ listVM: GroupListViewModel?, relayUrl: String, groupId: String) async -> Bool {
        guard let listVM, !isBusy else { return false }
        isBusy = true
        failed = false
        defer { isBusy = false }
        if case .failure = await listVM.leaveGroup(relayUrl: relayUrl, groupId: groupId) {
            failed = true
            return false
        }
        return true
    }

    /// Only after leaving failed: the relay may still have this account as a member.
    /// True once the group is gone.
    func removeFromList(_ listVM: GroupListViewModel?, relayUrl: String, groupId: String) async -> Bool {
        guard let listVM, failed, !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        await listVM.removeFromList(relayUrl: relayUrl, groupId: groupId)
        failed = false
        return true
    }
}
