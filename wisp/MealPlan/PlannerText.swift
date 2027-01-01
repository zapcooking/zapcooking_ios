import Foundation
import SwiftUI

/// What the planner screen says, and when. Kept apart from the views so it can be
/// tested. Wording is Android's `strings.xml` unless noted.
nonisolated enum PlannerText {

    static let notConfirmed = "This week couldn't be loaded. Check your connection and try again."
    static let notConfirmedWithPlan = "We couldn't check for newer changes to this week, so you can't edit it yet."
    static let saveFailed = "Your changes to this week aren't saved yet. Check your connection and try again."
    static let signerRefused = "Your signer didn't approve this save, so your changes to this week aren't saved. Check your signer and try again."
    static let dropped = "Your last change wasn't saved. This week was changed on another device and can't be edited here."
    static let refreshFailed = "This week couldn't be refreshed. Check your connection and try again."
    static let savedRecipesFailed = "Your saved recipes couldn't be loaded."
    static let tryAgain = "Try again"
    static let retry = "Retry"
    /// In an editor that was open when both sides turned out to have changed the week.
    static let choiceNeeded = "This change isn't saved. Close this to see why."
    static let showingMine = "Showing your version"
    static let showingOther = "Showing the other version"
    static let seeMine = "See mine"
    static let seeOther = "See the other version"
    static let keepMine = "Keep mine"
    static let useOther = "Use the other version"

    /// Names everything that was changed on both sides, so the cook knows what they're
    /// choosing.
    static func conflict(_ spots: [PlannerSpot]) -> String {
        let names = spots.map { spot in
            switch spot {
            case .meal(let day, let meal): "\(self.day(day)) \(self.meal(meal).lowercased())"
            case .dayNotes(let day): "\(self.day(day)) notes"
            case .weekNotes: "Week notes"
            }
        }
        guard spots.count == 1, let name = names.first else {
            return "These were changed here and somewhere else: \(names.joined(separator: ", ")). "
                + "Your changes to this week aren't saved yet. Choose one version for all of them. "
                + "All other changes will be kept."
        }
        let isMeal = if case .meal = spots[0] { true } else { false }
        return "\(name) \(isMeal ? "was" : "were") changed here and somewhere else, so your changes to this week "
            + "aren't saved yet. Choose which version to keep. All other changes will be kept."
    }
    static let locked = "Couldn't unlock this week's plan"
    static let lockedBody = "The plan exists but couldn't be decrypted — your signer may have denied the request."
    static let readOnly = "This week was created by a newer version of Zap Cooking and is read-only here."

    /// Why a week can't be edited. `hasToChoose`: it was changed on another device too, and
    /// the cook hasn't picked a version yet.
    static func cannotEdit(_ state: PlannerWeekState?, hasToChoose: Bool = false) -> String {
        if hasToChoose { return choiceNeeded }
        return switch state {
        case .loaded: readOnly
        case .decryptFailed: locked
        default: notConfirmedWithPlan
        }
    }

    static func day(_ key: MealPlanDayKey) -> String {
        switch key {
        case .mon: "Monday"
        case .tue: "Tuesday"
        case .wed: "Wednesday"
        case .thu: "Thursday"
        case .fri: "Friday"
        case .sat: "Saturday"
        case .sun: "Sunday"
        }
    }

    static func meal(_ key: MealSlotKey) -> String {
        switch key {
        case .breakfast: "Breakfast"
        case .lunch: "Lunch"
        case .dinner: "Dinner"
        case .snack: "Snack"
        }
    }

    /// One VoiceOver item per meal: "Monday dinner, Shakshuka".
    static func spoken(_ day: MealPlanDayKey, _ meal: MealSlotKey, _ title: String?) -> String {
        "\(self.day(day)) \(self.meal(meal).lowercased()), \(title ?? "empty")"
    }

    /// Typed text as it is saved: ends trimmed, as on Android, and nothing else
    /// changed. Windows line breaks from a paste become plain ones.
    static func clean(_ typed: String) -> String {
        typed.replacingOccurrences(of: "\r\n", with: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// The day to mark as today, or nil when `weekId` isn't today's week.
    static func today(in weekId: String, today: MealPlanWeek.Day) -> MealPlanDayKey? {
        guard MealPlanWeek.weekId(for: today) == weekId else { return nil }
        return MealPlanDayKey.allCases[today.isoWeekday - 1]
    }

    /// A day's date in `weekId`, such as "Dec 18".
    static func date(of day: MealPlanDayKey, in weekId: String) -> String {
        guard let monday = MealPlanWeek.monday(of: weekId),
              let offset = MealPlanDayKey.allCases.firstIndex(of: day) else { return "" }
        return MealPlanWeek.monthDay(monday.adding(days: offset))
    }
}

/// A problem that stays under the header until it's solved. Android shows save
/// errors as a toast, which is easy to miss.
nonisolated struct PlannerNotice: Identifiable, Equatable {
    enum Kind: String { case saveFailed, signerRefused, conflict, dropped, refreshFailed }

    let kind: Kind
    let weekId: String
    /// Set when the notice is about a week that isn't on screen.
    let weekLabel: String?
    /// For `.conflict`: what was changed on both sides.
    var spots: [PlannerSpot] = []

    var id: String { "\(weekId)-\(kind.rawValue)" }
    var canRetry: Bool { kind != .dropped && kind != .conflict }

    var text: String {
        switch kind {
        case .saveFailed: PlannerText.saveFailed
        case .signerRefused: PlannerText.signerRefused
        case .conflict: PlannerText.conflict(spots)
        case .dropped: PlannerText.dropped
        case .refreshFailed: PlannerText.refreshFailed
        }
    }

    /// Problems with saving are shown for every week, so moving to another week
    /// can't hide them. The week on screen comes first.
    static func all(
        visible: String, unsaved: [String: PlannerUnsaved], dropped: Set<String>, refreshFailed: Set<String>,
        conflicts: [String: PlannerConflict] = [:]
    ) -> [PlannerNotice] {
        let weeks = Set(unsaved.keys).union(refreshFailed.contains(visible) ? [visible] : [])
        return weeks.sorted { ($0 == visible ? "" : $0) < ($1 == visible ? "" : $1) }.compactMap { week in
            let kind: Kind
            switch unsaved[week] {
            case .failed: kind = .saveFailed
            case .signerRefused: kind = .signerRefused
            case .conflict: kind = .conflict
            case .blocked where dropped.contains(week): kind = .dropped
            case .blocked, .saving: return nil
            case nil: kind = .refreshFailed
            }
            return PlannerNotice(
                kind: kind, weekId: week, weekLabel: week == visible ? nil : MealPlanWeek.displayRange(week),
                spots: kind == .conflict ? conflicts[week]?.spots ?? [] : []
            )
        }
    }
}

/// Decides what VoiceOver says when something changes without the cook touching it.
nonisolated struct PlannerAnnouncer {
    private var state: String?
    private var failed: Set<String> = []
    private var notices: Set<String> = []

    mutating func update(
        weekId: String, state new: PlannerWeekState?, notices newNotices: [PlannerNotice],
        unsaved: [String: PlannerUnsaved]
    ) -> String? {
        var spoken: [String] = []

        let problem: String? = switch new {
        case .notConfirmed(nil): PlannerText.notConfirmed
        case .notConfirmed: PlannerText.notConfirmedWithPlan
        case .decryptFailed: PlannerText.locked
        default: nil
        }
        let key = problem.map { weekId + $0 }
        if let problem, key != state { spoken.append(problem) }
        state = key

        for notice in newNotices where !notices.contains(notice.id) {
            spoken.append([notice.weekLabel, notice.text].compactMap { $0 }.joined(separator: ". "))
        }
        notices = Set(newNotices.map(\.id))

        // A normal save says nothing. One that failed first does.
        let done = failed.filter { week in unsaved[week] == nil && !newNotices.contains { $0.weekId == week } }
        if !done.isEmpty { spoken.append("Saved") }
        failed = failed.subtracting(done).union(unsaved.filter { $0.value != .saving }.keys)

        return spoken.isEmpty ? nil : spoken.joined(separator: " ")
    }
}

/// The app's text sizes (`AppFont`), as text styles, so the planner also follows
/// the size set in iOS Settings. At the standard size they're the same or 1 point
/// off.
@MainActor
enum PlannerFont {
    private static var large: Bool { AppSettings.shared.largeText }
    static var title: Font { (large ? Font.body : .callout).weight(.semibold) }
    static var body: Font { large ? .body : .subheadline }
    static var small: Font { large ? .footnote : .caption }
    static var label: Font { large ? .footnote : .caption2 }
}
