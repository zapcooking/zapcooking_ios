import Foundation

/// Day keys in ISO order (contract rule 3).
nonisolated enum MealPlanDayKey: String, CaseIterable {
    case mon, tue, wed, thu, fri, sat, sun
}

/// Meal slots (contract rule 4).
nonisolated enum MealSlotKey: String, CaseIterable {
    case breakfast, lunch, dinner, snack
}

/// A validated meal plan. `json` is the whole payload, unknown fields included,
/// and is what gets saved; the accessors only read from it.
nonisolated struct MealPlan: Equatable {
    let json: MealPlanJSON.Object

    var week: String { json["week"]?.stringValue ?? "" }
    var days: MealPlanJSON.Object { json["days"]?.objectValue ?? [:] }
    var notes: String? { json["notes"]?.stringValue }
    var createdAt: Int { json["createdAt"]?.secondsValue ?? 0 }
    var updatedAt: Int { json["updatedAt"]?.secondsValue ?? 0 }

    /// Made by a newer app: show it, never write it back (contract rule 1).
    var isReadOnly: Bool { MealPlanSchema.isNewerVersion(json["schemaVersion"]) }

    func day(_ key: MealPlanDayKey) -> MealPlanJSON.Object? { days[key.rawValue]?.objectValue }

    func dayNotes(_ key: MealPlanDayKey) -> String? { day(key)?["notes"]?.stringValue }

    func slot(_ day: MealPlanDayKey, _ slot: MealSlotKey) -> MealPlanJSON.Object? {
        self.day(day)?["slots"]?.objectValue?[slot.rawValue]?.objectValue
    }
}

/// Outcome of reading a decrypted payload. A failure is never an empty week.
nonisolated enum MealPlanPayloadResult: Equatable {
    case ok(MealPlan)
    case decryptFailed(String)
}

/// The decrypted meal-plan payload, schemaVersion 1. Web's
/// `docs/mealplan-contract.md` is frozen and this implements it: invalid slot
/// entries are dropped, unknown fields are kept at every level (plan, day, slot),
/// and a version above 1 is read-only.
///
/// Port of web `schema.ts` / Android `mealplan/Schema.kt`. Where the two disagree
/// on malformed input, this follows web, except for the two cases marked
/// "stricter" below, where web would let a save replace data nobody could read.
nonisolated enum MealPlanSchema {

    static let version = 1
    static let malformedMessage = "Malformed meal plan payload"

    /// Read plaintext JSON. Broken JSON is a failure, not an empty week.
    static func parse(_ plaintext: String, weekId: String, now: Int = NostrClock.now()) -> MealPlanPayloadResult {
        guard let raw = try? MealPlanJSON.parse(plaintext) else { return .decryptFailed(malformedMessage) }
        return validate(raw, weekId: weekId, now: now)
    }

    /// Validate a payload. `weekId` comes from the d-tag, which wins over the
    /// payload's own `week` (contract rule 2).
    static func validate(_ raw: MealPlanJSON, weekId: String, now: Int = NostrClock.now()) -> MealPlanPayloadResult {
        guard case .object(var plan) = raw else { return .decryptFailed(malformedMessage) }

        // Stricter than web: `days` of some other shape is unreadable data. Web
        // shows an empty, editable week, and the next save would erase it.
        let rawDays: MealPlanJSON.Object
        switch plan["days"] {
        case nil, .null?: rawDays = [:]
        case .object(let days)?: rawDays = days
        default: return .decryptFailed(malformedMessage)
        }

        // Kept exactly as written when it's newer, so `isReadOnly` stays true.
        if !isNewerVersion(plan["schemaVersion"]), plan["schemaVersion"]?.numberValue == nil {
            plan["schemaVersion"] = .int(Int64(version))
        }
        plan["week"] = .string(weekId)
        if plan["createdAt"]?.numberValue == nil { plan["createdAt"] = .int(Int64(now)) }
        if plan["updatedAt"]?.numberValue == nil { plan["updatedAt"] = .int(Int64(now)) }
        if plan["notes"]?.stringValue == nil { plan["notes"] = nil }

        var days: MealPlanJSON.Object = [:]
        for key in MealPlanDayKey.allCases {
            if let day = validateDay(rawDays[key.rawValue]) { days[key.rawValue] = .object(day) }
        }
        plan["days"] = .object(days)
        return .ok(MealPlan(json: plan))
    }

    static func empty(weekId: String, now: Int = NostrClock.now()) -> MealPlan {
        MealPlan(json: [
            "schemaVersion": .int(Int64(version)),
            "week": .string(weekId),
            "days": .object([:]),
            "createdAt": .int(Int64(now)),
            "updatedAt": .int(Int64(now)),
        ])
    }

    static func serialize(_ plan: MealPlan) throws -> String {
        try MealPlanJSON.object(plan.json).serialized()
    }

    /// Stricter than web: a version written as a string (`"2"`) also counts, as it
    /// does on Android. Web reads it as version 1 and would save over it.
    static func isNewerVersion(_ raw: MealPlanJSON?) -> Bool {
        guard let raw else { return false }
        let number = raw.numberValue ?? raw.stringValue.flatMap { Double($0) }
        return (number ?? 0) > Double(version)
    }

    // MARK: - Internals

    private static func validateDay(_ raw: MealPlanJSON?) -> MealPlanJSON.Object? {
        guard var day = raw?.objectValue else { return nil }
        if let rawSlots = day["slots"]?.objectValue {
            var slots: MealPlanJSON.Object = [:]
            for key in MealSlotKey.allCases {
                if let slot = rawSlots[key.rawValue], isValidSlot(slot) { slots[key.rawValue] = slot }
            }
            day["slots"] = .object(slots)
        } else {
            day["slots"] = nil
        }
        if day["notes"]?.stringValue == nil { day["notes"] = nil }
        return day
    }

    /// Contract rules 5 and 9. A valid entry is kept whole, extras included.
    private static func isValidSlot(_ raw: MealPlanJSON) -> Bool {
        guard let slot = raw.objectValue else { return false }
        switch slot["type"]?.stringValue {
        case "recipe": return slot["a"]?.stringValue?.isEmpty == false
        case "text": return slot["text"]?.stringValue?.isEmpty == false
        default: return false
        }
    }
}
