import Foundation
import Testing
@testable import wisp

/// Saving a profile changes only what the user edited. A kind-0 can also hold
/// the display name twice: `display_name`, and the deprecated `displayName`
/// some clients still read first.
@MainActor
struct ProfileEditMergeTests {
    private func saved(
        _ json: [String: String], loaded: [String: String] = [:], edited: [String: String]
    ) -> [String: String] {
        ProfileEditViewModel.merge(edited, loaded, onto: json).compactMapValues { $0 as? String }
    }

    @Test func renameUpdatesBothKeys() {
        #expect(saved(["display_name": "Old", "displayName": "Old"],
                      loaded: ["display_name": "Old"], edited: ["display_name": " New "])
            == ["display_name": "New", "displayName": "New"])
    }

    @Test func anySaveRepairsAMismatch() {
        #expect(saved(["display_name": "Reminder", "displayName": "Renewal"],
                      loaded: ["display_name": "Reminder"], edited: ["display_name": "Reminder"])
            == ["display_name": "Reminder", "displayName": "Reminder"])
    }

    @Test func deprecatedKeyIsNeverAdded() {
        #expect(saved(["display_name": "Old", "website": "https://example.com"],
                      loaded: ["display_name": "Old"], edited: ["display_name": "New"])
            == ["display_name": "New", "website": "https://example.com"])
    }

    @Test func clearingRemovesBothKeys() {
        #expect(saved(["display_name": "Old", "displayName": "Old", "name": "me"],
                      loaded: ["display_name": "Old", "name": "me"], edited: ["display_name": "", "name": "me"])
            == ["name": "me"])
    }

    @Test func aNameTheFormNeverShowedIsKept() {
        #expect(saved(["displayName": "Only"], edited: ["display_name": ""]) == ["displayName": "Only"])
    }

    /// The form was still blank, or showed an older copy, when Save was tapped.
    @Test func untouchedFieldsAreNotErasedOrReverted() {
        #expect(saved(["name": "me", "about": "newer", "lud16": "a@b.c"],
                      loaded: ["about": "older"], edited: ["name": "", "about": "older", "lud16": "", "banner": "x"])
            == ["name": "me", "about": "newer", "lud16": "a@b.c", "banner": "x"])
    }
}
