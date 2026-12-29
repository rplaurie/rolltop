import Foundation
import RolltopCore

/// How the lists word the dates of notes and letters: the time for today, "yesterday", and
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

    /// When a letter was sent, such as "Yesterday", or when one that is waiting was
    /// written, or a draft edited.
    public func description(of row: MailboxModel.Row) -> String {
        switch row {
        case .letter(let letter):
            let text = text(for: letter.date)
            return text.prefix(1).capitalized + text.dropFirst()
        case .draft(let draft):
            return draft.editedAt.map { "Edited \(text(for: $0))" } ?? ""
        case .waiting(let letter):
            return "Written \(text(for: letter.writtenAt))"
        }
    }

    /// A time to wait for, less than a day away, such as "tomorrow at 9:00".
    func time(ofRetry date: Date) -> String {
        guard date > now else { return "in a moment" }
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: calendar.timeZone)
        let time = date.formatted(style.hour().minute())
        return calendar.isDate(date, inSameDayAs: now) ? "at \(time)" : "tomorrow at \(time)"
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
