import Foundation

/// One meal or note, the unit that two versions of a week are compared by.
nonisolated enum PlannerSpot: Hashable {
    case meal(MealPlanDayKey, MealSlotKey)
    case dayNotes(MealPlanDayKey)
    case weekNotes

    func value(in plan: MealPlan) -> MealPlanJSON? {
        switch self {
        case .meal(let day, let slot): plan.slot(day, slot).map(MealPlanJSON.object)
        case .dayNotes(let day): plan.dayNotes(day).map(MealPlanJSON.string)
        case .weekNotes: plan.notes.map(MealPlanJSON.string)
        }
    }

    /// The edit that puts `value` back here.
    func edit(to value: MealPlanJSON?) -> PlannerEdit {
        switch self {
        case .meal(let day, let slot): value?.objectValue.map { .setSlot(day, slot, $0) } ?? .clearSlot(day, slot)
        case .dayNotes(let day): .dayNotes(day, value?.stringValue ?? "")
        case .weekNotes: .weekNotes(value?.stringValue ?? "")
        }
    }

    /// By day, a day's notes after its meals, and the week's notes last.
    static let inOrder: [PlannerSpot] = MealPlanDayKey.allCases.flatMap { day in
        MealSlotKey.allCases.map { .meal(day, $0) } + [.dayNotes(day)]
    } + [.weekNotes]
}

/// Decides what happens to the cook's changes when a newer version of the week turns
/// up, saved somewhere else. Same rules as Android `mealplan/PlanCombine.kt`: the edits
/// are applied to the newer version, and everything else in it is kept, apart from
/// `restores`.
nonisolated enum PlannerCombine {

    nonisolated enum Outcome: Equatable {
        /// Only changed here: the change goes on top of the newer version.
        case mine
        /// Nothing of the cook's is left to save here.
        case newer
        /// Changed on both sides, differently. The cook has to choose.
        case ask
    }

    /// - Parameters:
    ///   - base: the version the cook's edits were made on.
    ///   - sent: saves from this phone that no relay confirmed. One can reach a relay
    ///     anyway, so what it held isn't somebody else's change.
    static func outcomes(
        base: MealPlan, edits: [PlannerEdit], newer: MealPlan, sent: [MealPlan]
    ) -> [PlannerSpot: Outcome] {
        let mine = edits.reduce(base) { $1.apply(to: $0) }
        var outcomes: [PlannerSpot: Outcome] = [:]
        for spot in Set(edits.map(\.spot)) {
            let was = spot.value(in: base), here = spot.value(in: mine), there = spot.value(in: newer)
            let changedThere = !same(there, was)
            let isOurs = changedThere && sent.contains { same(spot.value(in: $0), there) }
            if same(here, there) {
                outcomes[spot] = .newer
            } else if same(here, was), !isOurs {
                // Changed and changed back. With `isOurs`, an earlier save still has
                // the change, so changing it back has to be saved too.
                outcomes[spot] = .newer
            } else if !changedThere || isOurs {
                outcomes[spot] = .mine
            } else if edits.allSatisfy({ $0.spot != spot || $0.isFill }) {
                // Cheffy only fills empty meals, and this one isn't any more.
                outcomes[spot] = .newer
            } else {
                outcomes[spot] = .ask
            }
        }
        return outcomes
    }

    /// What the cook has to choose about, in the order it's on screen.
    static func asks(_ outcomes: [PlannerSpot: Outcome]) -> [PlannerSpot] {
        PlannerSpot.inOrder.filter { outcomes[$0] == .ask }
    }

    /// Edits that put back what `newer` undoes without anybody having changed it. An
    /// earlier save from this phone can turn up after the week moved on: it lacks what
    /// other devices saved since, and holds what the cook has decided against.
    ///
    /// - Parameters:
    ///   - base: the version the week moved on to.
    ///   - late: saves from this phone that no relay confirmed, dated after `base`.
    static func restores(base: MealPlan, edits: [PlannerEdit], newer: MealPlan, late: [MealPlan]) -> [PlannerEdit] {
        guard !late.isEmpty else { return [] }
        let edited = Set(edits.map(\.spot))
        return PlannerSpot.inOrder.filter { !edited.contains($0) }.compactMap { spot in
            let was = spot.value(in: base), there = spot.value(in: newer)
            guard !same(there, was), late.contains(where: { same(spot.value(in: $0), there) }) else { return nil }
            return spot.edit(to: was)
        }
    }

    /// Would the cook call these the same? A recipe is its address: the title is only
    /// a copy of its name.
    static func same(_ a: MealPlanJSON?, _ b: MealPlanJSON?) -> Bool { comparable(a) == comparable(b) }

    /// The same week, whenever it was saved.
    static func sameContent(_ a: MealPlan, _ b: MealPlan) -> Bool {
        func content(_ plan: MealPlan) -> MealPlanJSON.Object {
            plan.json.filter { $0.key != "createdAt" && $0.key != "updatedAt" }
        }
        return content(a) == content(b)
    }

    private static func comparable(_ value: MealPlanJSON?) -> MealPlanJSON? {
        func trimmed(_ text: String) -> String { text.trimmingCharacters(in: .whitespacesAndNewlines) }
        switch value {
        case nil, .null?:
            return nil
        case .string(let text)?:
            return trimmed(text).isEmpty ? nil : .string(trimmed(text))
        case .object(var fields)?:
            switch fields["type"]?.stringValue {
            case "recipe": fields["title"] = nil
            case "text": fields["text"] = (fields["text"]?.stringValue).map { .string(trimmed($0)) }
            default: break
            }
            return .object(fields)
        default:
            return value
        }
    }
}
