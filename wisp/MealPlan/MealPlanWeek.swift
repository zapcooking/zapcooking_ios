import Foundation

/// ISO-week identifiers for meal plans — the d-tag clock.
///
/// A week id is `{isoWeekYear}-W{ww}` (e.g. `2026-W29`): ISO 8601 weeks, Monday
/// start, week-numbering year (NOT calendar year: Jan 1–3 2027 fall in
/// `2026-W53`), zero-padded week. "Current week" follows the device's local
/// wall-clock date, per web `docs/mealplan-contract.md` (frozen).
///
/// The maths runs on plain calendar dates, not `Date`/`Calendar` week fields, so
/// no locale, first-weekday, 12/24-hour or daylight-saving setting can move a
/// week. Port of web `week.ts` / Android `mealplan/Week.kt`.
nonisolated enum MealPlanWeek {

    static let dTagPrefix = "mealplan-"

    /// A calendar date with no time or timezone (Android's `LocalDate`).
    struct Day: Hashable, Comparable {
        let year: Int
        let month: Int
        let day: Int

        static func < (a: Day, b: Day) -> Bool { a.ordinal < b.ordinal }

        /// Days since 1970-01-01, proleptic Gregorian.
        var ordinal: Int {
            let y = month <= 2 ? year - 1 : year
            let era = (y >= 0 ? y : y - 399) / 400
            let yearOfEra = y - era * 400
            let dayOfYear = (153 * (month + (month > 2 ? -3 : 9)) + 2) / 5 + day - 1
            let dayOfEra = yearOfEra * 365 + yearOfEra / 4 - yearOfEra / 100 + dayOfYear
            return era * 146_097 + dayOfEra - 719_468
        }

        init(year: Int, month: Int, day: Int) {
            self.year = year
            self.month = month
            self.day = day
        }

        init(ordinal: Int) {
            let z = ordinal + 719_468
            let era = (z >= 0 ? z : z - 146_096) / 146_097
            let dayOfEra = z - era * 146_097
            let yearOfEra = (dayOfEra - dayOfEra / 1460 + dayOfEra / 36_524 - dayOfEra / 146_096) / 365
            let dayOfYear = dayOfEra - (365 * yearOfEra + yearOfEra / 4 - yearOfEra / 100)
            let mp = (5 * dayOfYear + 2) / 153
            let month = mp < 10 ? mp + 3 : mp - 9
            self.init(
                year: yearOfEra + era * 400 + (month <= 2 ? 1 : 0),
                month: month,
                day: dayOfYear - (153 * mp + 2) / 5 + 1
            )
        }

        /// The local wall-clock date of `date`. The Gregorian calendar is named
        /// explicitly: a device set to the Buddhist or Japanese calendar would
        /// otherwise return that calendar's year.
        init(_ date: Date, timeZone: TimeZone) {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = timeZone
            let parts = calendar.dateComponents([.year, .month, .day], from: date)
            self.init(year: parts.year ?? 1970, month: parts.month ?? 1, day: parts.day ?? 1)
        }

        /// ISO weekday, Monday = 1 … Sunday = 7. (1970-01-01 was a Thursday.)
        var isoWeekday: Int { ((ordinal + 3) % 7 + 7) % 7 + 1 }

        func adding(days: Int) -> Day { Day(ordinal: ordinal + days) }
    }

    struct Parsed: Equatable {
        let year: Int
        let week: Int
    }

    /// Week id for a calendar date. The ISO week-numbering year and week are
    /// those of the week's Thursday.
    static func weekId(for day: Day) -> String {
        let thursday = day.adding(days: 4 - day.isoWeekday)
        let week = (thursday.ordinal - Day(year: thursday.year, month: 1, day: 1).ordinal) / 7 + 1
        return format(year: thursday.year, week: week)
    }

    /// Week id for "now" in the device's timezone.
    static func currentWeekId(now: Date = Date(), timeZone: TimeZone = .current) -> String {
        weekId(for: Day(now, timeZone: timeZone))
    }

    /// Number of ISO weeks (52 or 53) in an ISO week-numbering year.
    static func weeksInISOYear(_ isoYear: Int) -> Int {
        (firstMonday(of: isoYear + 1).ordinal - firstMonday(of: isoYear).ordinal) / 7
    }

    /// Parse a week id, or nil if malformed or out of range. ASCII digits only,
    /// as web's `\d` (no `u` flag) reads them.
    static func parse(_ weekId: String) -> Parsed? {
        let bytes = Array(weekId.utf8)
        guard bytes.count == 8, bytes[4] == UInt8(ascii: "-"), bytes[5] == UInt8(ascii: "W"),
              let year = number(bytes[0..<4]), let week = number(bytes[6..<8]),
              week >= 1, week <= weeksInISOYear(year) else { return nil }
        return Parsed(year: year, week: week)
    }

    static func isValid(_ weekId: String) -> Bool { parse(weekId) != nil }

    /// The Monday that starts the given week; nil for an invalid week id.
    static func monday(of weekId: String) -> Day? {
        guard let parsed = parse(weekId) else { return nil }
        return firstMonday(of: parsed.year).adding(days: (parsed.week - 1) * 7)
    }

    static func next(after weekId: String) -> String? {
        monday(of: weekId).map { self.weekId(for: $0.adding(days: 7)) }
    }

    static func previous(before weekId: String) -> String? {
        monday(of: weekId).map { self.weekId(for: $0.adding(days: -7)) }
    }

    static func dTag(for weekId: String) -> String { dTagPrefix + weekId }

    /// Inverse of `dTag(for:)`; nil when the d-tag isn't a valid meal-plan tag.
    static func weekId(fromDTag dTag: String) -> String? {
        guard dTag.hasPrefix(dTagPrefix) else { return nil }
        let weekId = String(dTag.dropFirst(dTagPrefix.count))
        return isValid(weekId) ? weekId : nil
    }

    /// Display range, e.g. `Week 29 (Jul 13–19)` or, across a month boundary,
    /// `Week 27 (Jun 29–Jul 5)`. English on every device, matching web and Android.
    static func displayRange(_ weekId: String) -> String? {
        guard let parsed = parse(weekId), let monday = monday(of: weekId) else { return nil }
        let sunday = monday.adding(days: 6)
        let end = monday.month == sunday.month ? "\(sunday.day)" : monthDay(sunday)
        return "Week \(parsed.week) (\(monthDay(monday))–\(end))"
    }

    // MARK: - Internals

    private static let months = ["Jan", "Feb", "Mar", "Apr", "May", "Jun",
                                 "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"]

    private static func monthDay(_ day: Day) -> String { "\(months[day.month - 1]) \(day.day)" }

    /// Monday of W01. Jan 4 is always inside week 1 of its ISO year.
    private static func firstMonday(of isoYear: Int) -> Day {
        let jan4 = Day(year: isoYear, month: 1, day: 4)
        return jan4.adding(days: 1 - jan4.isoWeekday)
    }

    private static func format(year: Int, week: Int) -> String {
        // No-locale `String(format:)` always writes ASCII digits.
        String(format: "%04d-W%02d", year, week)
    }

    private static func number(_ digits: ArraySlice<UInt8>) -> Int? {
        var value = 0
        for byte in digits {
            guard (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte) else { return nil }
            value = value * 10 + Int(byte - UInt8(ascii: "0"))
        }
        return value
    }
}
