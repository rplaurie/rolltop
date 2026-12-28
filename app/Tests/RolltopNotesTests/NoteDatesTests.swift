import Foundation
import RolltopCore
@testable import RolltopNotes
import Testing

@Suite struct NoteDatesTests {
    private let calendar: Calendar
    private let dates: NoteDates

    init() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "Europe/Amsterdam"))
        self.calendar = calendar
        let now = try #require(calendar.date(from: DateComponents(year: 2027, month: 3, day: 1, hour: 15)))
        dates = NoteDates(now: now, calendar: calendar, locale: Locale(identifier: "en_GB"))
    }

    private func date(_ year: Int, _ month: Int, _ day: Int, _ hour: Int = 12, _ minute: Int = 0) throws -> Date {
        try #require(calendar.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute)))
    }

    private func note(created: Date?, edited: Date?) -> Entry {
        Entry(id: UUID(), kind: .note, parentId: nil, title: "", version: 1, createdAt: created, editedAt: edited, conflictOf: nil)
    }

    @Test func wordsDatesByHowLongAgoTheyWere() throws {
        #expect(dates.text(for: try date(2027, 3, 1, 9, 5)) == "today at 09:05")
        #expect(dates.text(for: try date(2027, 3, 1, 0, 0)) == "today at 00:00")
        #expect(dates.text(for: try date(2027, 2, 28, 23, 59)) == "yesterday")
        #expect(dates.text(for: try date(2027, 2, 27)) == "27 Feb")
        #expect(dates.text(for: try date(2026, 12, 31)) == "31 Dec 2026")
    }

    @Test func leavesOutMissingDates() throws {
        let created = try date(2027, 1, 4), edited = try date(2027, 2, 28)
        #expect(dates.descriptions(of: note(created: created, edited: edited)) == ["Created 4 Jan", "Edited yesterday"])
        #expect(dates.descriptions(of: note(created: nil, edited: edited)) == ["Edited yesterday"])
        #expect(dates.descriptions(of: note(created: nil, edited: nil)).isEmpty)
    }
}
