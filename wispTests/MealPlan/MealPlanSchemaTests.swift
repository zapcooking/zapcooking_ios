import Foundation
import Testing
@testable import wisp

/// Port of web `schema.test.ts` / Android `SchemaTest`, on the shared vectors,
/// plus the malformed input those vectors don't cover.
struct MealPlanSchemaTests {

    private let week = "2026-W29"

    private func fixtures() throws -> MealPlanJSON { try MealPlanFixtures.load("mealplan-schema.vectors") }

    private func validPayload() throws -> MealPlanJSON.Object {
        try #require(fixtures()["validPayload"]?.objectValue)
    }

    private func fixtureCase(_ id: String) throws -> MealPlanJSON {
        try #require(fixtures()["cases"]?.items.first { $0["id"]?.stringValue == id }, "no fixture case \(id)")
    }

    private func ok(_ raw: MealPlanJSON) throws -> MealPlan {
        guard case .ok(let plan) = MealPlanSchema.validate(raw, weekId: week) else {
            Issue.record("expected a plan")
            throw CancellationError()
        }
        return plan
    }

    private func reload(_ plan: MealPlan) throws -> MealPlan {
        guard case .ok(let again) = try MealPlanSchema.parse(MealPlanSchema.serialize(plan), weekId: week) else {
            Issue.record("expected a plan")
            throw CancellationError()
        }
        return again
    }

    /// Merge `fields` into the object at `path`.
    private func merging(_ base: MealPlanJSON.Object, _ path: [String], _ fields: MealPlanJSON?) throws -> MealPlanJSON.Object {
        var base = base
        if let head = path.first {
            let child = try #require(base[head]?.objectValue)
            base[head] = .object(try merging(child, Array(path.dropFirst()), fields))
        } else {
            base.merge(try #require(fields?.objectValue)) { $1 }
        }
        return base
    }

    // MARK: - Shared vectors

    /// A case added to the fixture must be added here too.
    @Test func everyFixtureCaseIsCovered() throws {
        #expect(try #require(fixtures()["cases"]).items.compactMap { $0["id"]?.stringValue } == [
            "accept-union-branches", "round-trip", "preserve-unknown-fields", "schema-v2-readonly",
            "dtag-week-wins", "drop-invalid-slots", "ignore-unknown-day-keys", "default-missing-fields",
            "reject-unusable", "create-empty-skeleton",
        ])
    }

    @Test func acceptUnionBranches() throws {
        let expected = try #require(fixtureCase("accept-union-branches")["expected"])
        let plan = try ok(.object(validPayload()))
        #expect(!plan.isReadOnly)
        #expect(plan.slot(.mon, .breakfast) == expected["breakfast"]?.objectValue)
        #expect(plan.slot(.mon, .lunch) == expected["lunch"]?.objectValue)
        #expect(plan.dayNotes(.mon) == expected["dayNotes"]?.stringValue)
        #expect(plan.notes == expected["weekNotes"]?.stringValue)
        #expect(plan.createdAt == expected["createdAt"]?.secondsValue)
    }

    @Test func roundTrip() throws {
        let payload = try validPayload()
        let saved = try MealPlanJSON.parse(MealPlanSchema.serialize(ok(.object(payload))))
        #expect(saved == .object(payload))
    }

    @Test func preserveUnknownFields() throws {
        let c = try fixtureCase("preserve-unknown-fields")
        var payload = try merging(validPayload(), [], c["inject"]?["top"])
        payload = try merging(payload, ["days", "mon"], c["inject"]?["day"])
        payload = try merging(payload, ["days", "mon", "slots", "breakfast"], c["inject"]?["slot"])
        let saved = try MealPlanJSON.parse(MealPlanSchema.serialize(ok(.object(payload))))
        #expect(saved == .object(payload))
        let mon = saved["days"]?["mon"]
        #expect(saved["futureFeature"] == c["expected"]?["futureFeature"])
        #expect(mon?["dayLevelExtra"] == c["expected"]?["dayLevelExtra"])
        #expect(mon?["slots"]?["breakfast"]?["servings"] == c["expected"]?["servings"])
    }

    @Test func schemaV2IsReadOnly() throws {
        let c = try fixtureCase("schema-v2-readonly")
        let plan = try ok(.object(merging(validPayload(), [], c["overrides"])))
        #expect(plan.isReadOnly)
        #expect(plan.json["schemaVersion"] == c["expected"]?["schemaVersion"])
        #expect(plan.slot(.mon, .breakfast) != nil)
    }

    @Test func dTagWeekWins() throws {
        let c = try fixtureCase("dtag-week-wins")
        let plan = try ok(.object(merging(validPayload(), [], c["overrides"])))
        #expect(plan.week == c["expected"]?["week"]?.stringValue)
    }

    @Test func dropInvalidSlots() throws {
        let c = try fixtureCase("drop-invalid-slots")
        let plan = try ok(.object(merging(validPayload(), ["days", "mon", "slots"], c["injectSlots"])))
        #expect(plan.slot(.mon, .dinner) == nil)
        #expect(plan.slot(.mon, .snack) == nil)
        #expect(plan.slot(.mon, .breakfast) != nil)
        #expect(plan.dayNotes(.mon) == c["expected"]?["dayNotes"]?.stringValue)
    }

    @Test func ignoreUnknownDayKeys() throws {
        let c = try fixtureCase("ignore-unknown-day-keys")
        let plan = try ok(.object(merging(validPayload(), ["days"], c["injectDays"])))
        #expect(Set(plan.days.keys) == ["mon"])
    }

    @Test func defaultMissingFields() throws {
        let c = try fixtureCase("default-missing-fields")
        let plan = try ok(#require(c["payload"]))
        #expect(!plan.isReadOnly)
        #expect(plan.json["schemaVersion"] == c["expected"]?["schemaVersion"])
        #expect(plan.week == c["expected"]?["week"]?.stringValue)
        #expect(plan.days.isEmpty)
        #expect(plan.createdAt > 0)
    }

    @Test func rejectUnusable() throws {
        let payloads = try #require(fixtureCase("reject-unusable")["payloads"]).items
        #expect(payloads.count == 3)
        for payload in payloads {
            #expect(MealPlanSchema.validate(payload, weekId: week) == .decryptFailed(MealPlanSchema.malformedMessage))
        }
    }

    @Test func createEmptySkeleton() throws {
        let expected = try #require(fixtureCase("create-empty-skeleton")["expected"])
        let plan = MealPlanSchema.empty(weekId: week)
        #expect(plan.json["schemaVersion"] == expected["schemaVersion"])
        #expect(plan.week == expected["week"]?.stringValue)
        #expect(plan.days.isEmpty)
        #expect(try reload(plan) == plan)
        #expect(!plan.isReadOnly)
    }

    // MARK: - Beyond the vectors

    @Test(arguments: ["", "{not valid json", "{\"days\":", "null", "\"text\"", "[]", "7"])
    func brokenPlaintextIsAFailure(_ plaintext: String) {
        #expect(MealPlanSchema.parse(plaintext, weekId: week) == .decryptFailed(MealPlanSchema.malformedMessage))
    }

    /// Web reads these as an empty, editable week; the next save would erase them.
    @Test(arguments: [#"{"days":[]}"#, #"{"days":"mon"}"#, #"{"days":3}"#])
    func unreadableDaysIsAFailure(_ plaintext: String) {
        #expect(MealPlanSchema.parse(plaintext, weekId: week) == .decryptFailed(MealPlanSchema.malformedMessage))
    }

    @Test(arguments: ["2", "1.5", "99999999999", "1e30"])
    func anyVersionAboveOneIsReadOnly(_ version: String) throws {
        let plan = try ok(.parse(#"{"schemaVersion":\#(version),"days":{}}"#))
        #expect(plan.isReadOnly)
        #expect(try plan.json["schemaVersion"] == .parse(version))
    }

    @Test(arguments: ["1", "0", "null", "true", #""2""#])
    func otherVersionsAreEditable(_ version: String) throws {
        #expect(try !ok(.parse(#"{"schemaVersion":\#(version)}"#)).isReadOnly)
    }

    @Test func wrongTypesAreDroppedWithoutLosingTheRest() throws {
        let plan = try ok(.parse(#"""
        {"notes":5,"extra":true,"createdAt":"1789000000","days":{
          "mon":{"notes":["x"],"slots":[1],"mood":"calm"},
          "tue":{"slots":{"lunch":{"type":{},"a":"x"},"dinner":{"type":"recipe","a":7},
                          "snack":{"type":"text","text":""},"breakfast":{"type":"text","text":"Eggs"}}}}}
        """#))
        #expect(plan.notes == nil)
        #expect(plan.json["extra"] == .bool(true))
        #expect(plan.createdAt != 1_789_000_000)
        #expect(plan.day(.mon) == ["mood": .string("calm")])
        #expect(plan.day(.tue)?["slots"]?.objectValue?.keys.sorted() == ["breakfast"])
    }

    @Test(arguments: ["null", "7", #""text""#, "[]", "true"])
    func aBadDayOrSlotIsDroppedAndTheRestKept(_ bad: String) throws {
        let plan = try ok(.parse(#"""
        {"days":{"mon":\#(bad),"tue":{"slots":\#(bad),"notes":"n"},
                 "wed":{"slots":{"lunch":\#(bad),"dinner":{"type":"text","text":"Soup"}}}}}
        """#))
        #expect(plan.day(.mon) == nil)
        #expect(plan.day(.tue) == ["notes": .string("n")])
        #expect(plan.slot(.wed, .lunch) == nil)
        #expect(plan.slot(.wed, .dinner) == PlannerMutations.textSlot("Soup"))
    }

    @Test func unknownValuesKeepTheirTypeAtEveryLevel() throws {
        let values = #""n":null,"i":9007199254740993,"d":0.1,"t":true,"o":1,"l":[1,true,null],"m":{"x":{"y":false}}"#
        let payload = try MealPlanJSON.parse(#"""
        {"schemaVersion":1,"week":"2026-W29","createdAt":1,"updatedAt":2,\#(values),"days":{"mon":{\#(values),
         "slots":{"dinner":{"type":"text","text":"Soup",\#(values)}}}}}
        """#)
        #expect(try MealPlanJSON.parse(MealPlanSchema.serialize(ok(payload))) == payload)
        #expect(payload["t"] != payload["o"])
    }

    @Test func unknownValuesKeepTheirTypeAndPrecision() throws {
        let extra = #"{"a":9007199254740993,"b":18446744073709551615,"c":0.1,"d":true,"e":1,"f":null,"g":"a/b \"é\" 🍲\n","h":[{}]}"#
        let plan = try ok(.parse(#"{"extra":\#(extra)}"#))
        let text = try MealPlanSchema.serialize(plan)
        #expect(text.contains(#""extra":\#(extra)"#))
        #expect(try reload(plan) == plan)
    }
}
