import Observation

/// One visit to Room info: leaving the group, and what's left if that fails. The screen owns it,
/// because `GroupRoomViewModel` is made again whenever `MessagesView` redraws.
@Observable
@MainActor
final class GroupLeaving {
    private(set) var isBusy = false
    /// Set when the last try to leave failed. Room info then shows it and offers `removeFromList`.
    private(set) var whyNot: String?

    /// True once the group is gone.
    func leave(_ listVM: GroupListViewModel?, relayUrl: String, groupId: String) async -> Bool {
        guard let listVM, !isBusy else { return false }
        isBusy = true
        whyNot = nil
        defer { isBusy = false }
        if case .failure(let error) = await listVM.leaveGroup(relayUrl: relayUrl, groupId: groupId) {
            whyNot = GroupRoomViewModel.describeLeave(error)
            return false
        }
        return true
    }

    /// Only after leaving failed: the relay may still have this account as a member.
    /// True once the group is gone.
    func removeFromList(_ listVM: GroupListViewModel?, relayUrl: String, groupId: String) async -> Bool {
        guard let listVM, whyNot != nil, !isBusy else { return false }
        isBusy = true
        defer { isBusy = false }
        await listVM.removeFromList(relayUrl: relayUrl, groupId: groupId)
        whyNot = nil
        return true
    }
}
