import Foundation

/// The times a transcript shows: under each prompt and reply, and beside each chat in the sidebar and the archive.
/// Always in the user's own time zone. A row stored without a time (an older log) has none, and shows nothing
/// rather than a made-up one.
public enum TranscriptStamp {
    /// What a stored row without a time carries in its `Date` field. Never written back to disk.
    public static let unknown = Date.distantPast

    /// The date when it is a real one; nil for `unknown`.
    public static func known(_ date: Date?) -> Date? {
        guard let date, date > unknown.addingTimeInterval(1) else { return nil }
        return date
    }

    /// "Dec 15, 2:41 PM" — the year added when it isn't this year ("Dec 15, 2025, 2:41 PM").
    public static func short(_ date: Date, now: Date = .now, timeZone: TimeZone = .current,
                             locale: Locale = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let base = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
        var day = base.month(.abbreviated).day()
        if calendar.component(.year, from: date) != calendar.component(.year, from: now) { day = day.year() }
        // Date and time formatted apart and joined with a comma: together, recent systems write "Dec 15 at 2:41 PM".
        return date.formatted(day) + ", " + date.formatted(base.hour().minute(.twoDigits))
    }

    /// "Tuesday, December 15, 2026 at 2:41:07 PM PST" — the hover text.
    public static func full(_ date: Date, timeZone: TimeZone = .current, locale: Locale = .current) -> String {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = timeZone
        let style = Date.FormatStyle(locale: locale, calendar: calendar, timeZone: timeZone)
            .weekday(.wide).month(.wide).day().year().hour().minute(.twoDigits).second(.twoDigits)
            .timeZone(.specificName(.short))
        return date.formatted(style)
    }
}
