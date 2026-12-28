import Foundation
import RolltopCore

/// How the note list words a note's dates: the time for today, "yesterday", and
/// otherwise the day, with the year only if it isn't this one.
public struct NoteDates {
    private let now: Date
    private let calendar: Calendar
    private let locale: Locale

    public init(now: Date = .now, calendar: Calendar = .current, locale: Locale = .current) {
        self.now = now
        self.calendar = calendar
        self.locale = locale
    }

    /// What is known about when `note` was created and edited, such as "Created
    /// 3 Dec" and "Edited yesterday". A missing date is left out.
    public func descriptions(of note: Entry) -> [String] {
        [note.createdAt.map { "Created \(text(for: $0))" }, note.editedAt.map { "Edited \(text(for: $0))" }]
            .compactMap(\.self)
    }

    func text(for date: Date) -> String {
        var style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        if calendar.isDate(date, inSameDayAs: now) {
            return "today at \(date.formatted(style.hour().minute()))"
        }
        if let yesterday = calendar.date(byAdding: .day, value: -1, to: now), calendar.isDate(date, inSameDayAs: yesterday) {
            return "yesterday"
        }
        style = style.day().month(.abbreviated)
        if !calendar.isDate(date, equalTo: now, toGranularity: .year) { style = style.year() }
        return date.formatted(style)
    }
}
