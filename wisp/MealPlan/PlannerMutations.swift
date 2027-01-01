import Foundation

/// One change the cook made, kept as a value so it can be applied again to a newer
/// version of the week. Applying one twice gives the same plan.
nonisolated enum PlannerEdit: Equatable, Codable {
    case setSlot(MealPlanDayKey, MealSlotKey, MealPlanJSON.Object)
    /// Only fills an empty meal. Checked again each time it's applied, so it never
    /// replaces a meal another device added in the meantime.
    case fillSlot(MealPlanDayKey, MealSlotKey, MealPlanJSON.Object)
    case clearSlot(MealPlanDayKey, MealSlotKey)
    case dayNotes(MealPlanDayKey, String)
    case weekNotes(String)

    /// The meal or note it changes.
    var spot: PlannerSpot {
        switch self {
        case .setSlot(let day, let slot, _), .fillSlot(let day, let slot, _), .clearSlot(let day, let slot):
            .meal(day, slot)
        case .dayNotes(let day, _): .dayNotes(day)
        case .weekNotes: .weekNotes
        }
    }

    var isFill: Bool {
        if case .fillSlot = self { return true }
        return false
    }

    func apply(to plan: MealPlan) -> MealPlan {
        switch self {
        case .setSlot(let day, let slot, let entry): return PlannerMutations.setSlot(plan, day, slot, to: entry)
        case .fillSlot(let day, let slot, let entry):
            return plan.slot(day, slot) == nil ? PlannerMutations.setSlot(plan, day, slot, to: entry) : plan
        case .clearSlot(let day, let slot): return PlannerMutations.clearSlot(plan, day, slot)
        case .dayNotes(let day, let notes): return PlannerMutations.setDayNotes(plan, day, to: notes)
        case .weekNotes(let notes): return PlannerMutations.setWeekNotes(plan, to: notes)
        }
    }
}

/// Pure edits to a `MealPlan`. Each returns a new plan and leaves every field it
/// doesn't own untouched (contract rule 8). Port of Android
/// `mealplan/PlannerMutations.kt`, without `applyGeneratedPlan`: `CheffyPlanModel.add`
/// makes ordinary edits instead.
nonisolated enum PlannerMutations {

    static func recipeSlot(a: String, title: String? = nil) -> MealPlanJSON.Object {
        var slot: MealPlanJSON.Object = ["type": .string("recipe"), "a": .string(a)]
        if let title { slot["title"] = .string(title) }
        return slot
    }

    static func textSlot(_ text: String) -> MealPlanJSON.Object {
        ["type": .string("text"), "text": .string(text)]
    }

    static func setSlot(_ plan: MealPlan, _ day: MealPlanDayKey, _ slot: MealSlotKey,
                        to entry: MealPlanJSON.Object) -> MealPlan {
        withDay(plan, day) { fields in
            var slots = fields["slots"]?.objectValue ?? [:]
            slots[slot.rawValue] = .object(entry)
            fields["slots"] = .object(slots)
        }
    }

    static func clearSlot(_ plan: MealPlan, _ day: MealPlanDayKey, _ slot: MealSlotKey) -> MealPlan {
        withDay(plan, day) { fields in
            var slots = fields["slots"]?.objectValue ?? [:]
            slots[slot.rawValue] = nil
            fields["slots"] = slots.isEmpty ? nil : .object(slots)
        }
    }

    static func setDayNotes(_ plan: MealPlan, _ day: MealPlanDayKey, to notes: String) -> MealPlan {
        withDay(plan, day) { $0["notes"] = notes.isEmpty ? nil : .string(notes) }
    }

    static func setWeekNotes(_ plan: MealPlan, to notes: String) -> MealPlan {
        var json = plan.json
        json["notes"] = notes.isEmpty ? nil : .string(notes)
        return MealPlan(json: json)
    }

    /// Stamp `updatedAt` once per save, keeping `createdAt`. The result is later
    /// than both the plan's own stamp and `replacing`, the `created_at` of the
    /// newest version known for this week (0 if there is none). Without that, two
    /// saves in one second tie, and relays break a tie by lowest event id, which
    /// can keep the older week.
    ///
    /// `replacing` has no default so a caller can't forget it.
    static func stampForPublish(_ plan: MealPlan, now: Int, replacing: Int) -> MealPlan {
        let updated = max(now, after(plan.updatedAt), after(replacing))
        var json = plan.json
        if plan.createdAt <= 0 { json["createdAt"] = .int(Int64(now)) }
        json["updatedAt"] = .int(Int64(updated))
        return MealPlan(json: json)
    }

    // MARK: - Internals

    /// One second later, without trapping on an absurd stamp from another app.
    private static func after(_ seconds: Int) -> Int { seconds == .max ? .max : seconds + 1 }

    private static func withDay(_ plan: MealPlan, _ key: MealPlanDayKey,
                                _ mutate: (inout MealPlanJSON.Object) -> Void) -> MealPlan {
        var day = plan.day(key) ?? [:]
        mutate(&day)
        var days = plan.days
        days[key.rawValue] = .object(day)
        var json = plan.json
        json["days"] = .object(days)
        return MealPlan(json: json)
    }
}
