import Foundation
import Testing
@testable import wisp

/// Port of web `week.test.ts` / Android `WeekTest`, on the shared vectors.
struct MealPlanWeekTests {

    private func vectors(_ group: String) throws -> [MealPlanJSON] {
        let items = try #require(MealPlanFixtures.load("week.vectors")[group]).items
        try #require(!items.isEmpty)
        return items
    }

    private func int(_ json: MealPlanJSON?) throws -> Int { try #require(json?.secondsValue) }
    private func string(_ json: MealPlanJSON?) throws -> String { try #require(json?.stringValue) }

    @Test func weeksInISOYear_vectors() throws {
        for v in try vectors("weeksInISOYear") {
            #expect(try MealPlanWeek.weeksInISOYear(int(v["year"])) == int(v["expected"]))
        }
    }

    @Test func weekIdForDate_vectors() throws {
        for v in try vectors("weekIdForDate") {
            let date = try #require(v["date"])
            let day = try MealPlanWeek.Day(year: int(date["y"]), month: int(date["m"]), day: int(date["d"]))
            #expect(try MealPlanWeek.weekId(for: day) == string(v["expected"]))
        }
    }

    @Test func nextAndPreviousWeek_vectors() throws {
        for v in try vectors("nextWeekId") {
            #expect(try MealPlanWeek.next(after: string(v["input"])) == string(v["expected"]))
        }
        for v in try vectors("prevWeekId") {
            #expect(try MealPlanWeek.previous(before: string(v["input"])) == string(v["expected"]))
        }
    }

    @Test func mondayOfWeek_vectors() throws {
        for v in try vectors("mondayOfWeek") {
            let monday = try #require(MealPlanWeek.monday(of: string(v["input"])))
            #expect(try monday.isoWeekday == int(v["expectedDayOfWeek"]))
            #expect(try MealPlanWeek.weekId(for: monday) == string(v["expectedWeekId"]))
        }
    }

    @Test func dTag_vectors() throws {
        for v in try vectors("dTagRoundTrip") {
            let weekId = try string(v["weekId"]), dTag = try string(v["dTag"])
            #expect(MealPlanWeek.dTag(for: weekId) == dTag)
            #expect(MealPlanWeek.weekId(fromDTag: dTag) == weekId)
        }
        for v in try vectors("weekIdFromDTagReject") {
            #expect(try MealPlanWeek.weekId(fromDTag: string(v["input"])) == nil)
        }
    }

    @Test func validateAndParse_vectors() throws {
        for v in try vectors("isValidWeekId") {
            let input = try string(v["input"])
            #expect(try MealPlanWeek.isValid(input) == #require(v["expected"]?.flag), "\(input)")
        }
        for v in try vectors("parseWeekId") {
            let expected = try MealPlanWeek.Parsed(year: int(v["expected"]?["year"]), week: int(v["expected"]?["week"]))
            #expect(try MealPlanWeek.parse(string(v["input"])) == expected)
        }
    }

    @Test func displayRange_vectors() throws {
        for v in try vectors("weekDisplayRange") {
            #expect(try MealPlanWeek.displayRange(string(v["input"])) == string(v["expected"]))
        }
    }

    /// Every day from 1990 to 2070, against Foundation's own ISO calendar.
    @Test func weekId_agreesWithFoundation() throws {
        var iso = Calendar(identifier: .iso8601)
        iso.timeZone = .gmt
        for ordinal in MealPlanWeek.Day(year: 1990, month: 1, day: 1).ordinal
            ..< MealPlanWeek.Day(year: 2070, month: 1, day: 1).ordinal {
            let date = Date(timeIntervalSince1970: Double(ordinal) * 86_400)
            let parts = iso.dateComponents([.yearForWeekOfYear, .weekOfYear, .year, .month, .day], from: date)
            let day = MealPlanWeek.Day(ordinal: ordinal)
            try #require(day == MealPlanWeek.Day(year: parts.year!, month: parts.month!, day: parts.day!))
            try #require(MealPlanWeek.weekId(for: day)
                == String(format: "%04d-W%02d", parts.yearForWeekOfYear!, parts.weekOfYear!))
        }
    }

    /// The same instant is Sunday night in Honolulu and Monday in Auckland.
    @Test func currentWeek_followsTheLocalDate() throws {
        let instant = Date(timeIntervalSince1970: 1_784_548_800) // 2026-07-20 12:00 UTC, a Monday
        let earlier = instant.addingTimeInterval(-6 * 3600) // 06:00 UTC, Sunday 20:00 in Honolulu
        let honolulu = try #require(TimeZone(identifier: "Pacific/Honolulu"))
        let auckland = try #require(TimeZone(identifier: "Pacific/Auckland"))
        #expect(MealPlanWeek.currentWeekId(now: earlier, timeZone: honolulu) == "2026-W29")
        #expect(MealPlanWeek.currentWeekId(now: earlier, timeZone: auckland) == "2026-W30")
    }

    /// Clocks go back on Sunday Nov 1 2026 in New York, making it 25 hours long.
    @Test func aClockChangeDoesNotMoveTheWeek() throws {
        let newYork = try #require(TimeZone(identifier: "America/New_York"))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = newYork
        func week(_ day: Int, _ hour: Int, _ minute: Int) throws -> String {
            let date = try #require(calendar.date(from: DateComponents(year: 2026, month: 11, day: day, hour: hour, minute: minute)))
            return MealPlanWeek.currentWeekId(now: date, timeZone: newYork)
        }
        #expect(try week(1, 0, 0) == "2026-W44")
        #expect(try week(1, 23, 59) == "2026-W44")
        #expect(try week(2, 0, 0) == "2026-W45")
        #expect(MealPlanWeek.next(after: "2026-W44") == "2026-W45")
        #expect(MealPlanWeek.monday(of: "2026-W45") == MealPlanWeek.Day(year: 2026, month: 11, day: 2))
    }

    @Test(arguments: ["2026-W29\n", " 2026-W29", "2026-w29", "٢٠٢٦-W٢٩", "2026-W2९", ""])
    func lookalikeWeekIdsAreRejected(_ input: String) {
        #expect(MealPlanWeek.parse(input) == nil)
        #expect(MealPlanWeek.monday(of: input) == nil)
        #expect(MealPlanWeek.displayRange(input) == nil)
    }
}
