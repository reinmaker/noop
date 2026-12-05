import Foundation

/// Yoop: a change to the activity log that the Coach proposes on an "Activity:" line. Nothing is written until
/// the wearer taps it on the card.
struct CoachActivityAction: Equatable {
    enum Kind: String, Equatable { case add, change, remove }
    let kind: Kind
    /// The saved activity to change or remove, by its start.
    var target: Date? = nil
    /// The type to add or change to; on a removal, which activity when two share a start.
    var sport: String? = nil
    var start: Date? = nil
    var end: Date? = nil

    /// The longest activity proposed in one line.
    static let maxSeconds = 12 * 3600

    /// Parse the text after "Activity:". Nil for anything that is not a complete, sensible action. Formats:
    /// `add | <sport> | <yyyy-MM-dd HH:mm> | <HH:mm>`,
    /// `change | <saved start> | <sport> | <HH:mm> | <HH:mm>`,
    /// `remove | <saved start> | <sport>` (the sport may be left out).
    static func parse(_ rest: String, calendar: Calendar = .current) -> CoachActivityAction? {
        let fields = rest.split(separator: "|", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"*`").union(.whitespaces)) }
        guard let first = fields.first, let kind = Kind(rawValue: first.lowercased()) else { return nil }
        let full = DateFormatter()
        full.locale = Locale(identifier: "en_US_POSIX")
        full.calendar = calendar
        full.timeZone = calendar.timeZone
        full.dateFormat = "yyyy-MM-dd HH:mm"
        func field(_ i: Int) -> String? { i < fields.count && !fields[i].isEmpty ? fields[i] : nil }
        /// A full date and time, or a clock time on `day` (the next day when it does not come after `after`).
        func moment(_ text: String, on day: Date?, after: Date? = nil) -> Date? {
            if let date = full.date(from: text) { return date }
            let parts = text.split(separator: ":")
            guard let day, parts.count == 2, let h = Int(parts[0]), let m = Int(parts[1]),
                  (0..<24).contains(h), (0..<60).contains(m),
                  let date = calendar.date(bySettingHour: h, minute: m, second: 0, of: day) else { return nil }
            if let after, date <= after { return calendar.date(byAdding: .day, value: 1, to: date) }
            return date
        }
        func span(_ start: Date, _ end: Date) -> Bool {
            end > start && end.timeIntervalSince(start) <= Double(maxSeconds)
        }

        switch kind {
        case .add:
            guard let sport = field(1).flatMap(sportName), let from = field(2).flatMap({ full.date(from: $0) }),
                  let to = field(3).flatMap({ moment($0, on: from, after: from) }), span(from, to) else { return nil }
            return CoachActivityAction(kind: .add, sport: sport, start: from, end: to)
        case .change:
            guard let target = field(1).flatMap({ full.date(from: $0) }),
                  let sport = field(2).flatMap(sportName),
                  let from = field(3).flatMap({ moment($0, on: target) }),
                  let to = field(4).flatMap({ moment($0, on: from, after: from) }), span(from, to) else { return nil }
            return CoachActivityAction(kind: .change, target: target, sport: sport, start: from, end: to)
        case .remove:
            guard let target = field(1).flatMap({ full.date(from: $0) }) else { return nil }
            return CoachActivityAction(kind: .remove, target: target, sport: field(2).flatMap(sportName))
        }
    }

    /// The catalog's spelling of a sport, else the Coach's own word with a capital ("Housework", "Parenting").
    static func sportName(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, trimmed.count <= 40 else { return nil }
        if let known = WorkoutCatalog.sport(named: trimmed) { return known.name }
        return trimmed.prefix(1).uppercased() + trimmed.dropFirst()
    }

    /// The activity block the Coach reads: what is saved, the stretches of raised heart rate with nothing saved,
    /// and how to propose a change.
    static func contextBlock(saved: [(start: Int, end: Int, sport: String)], stretches: [UnloggedActivity.Stretch],
                             calendar: Calendar = .current) -> String {
        let full = DateFormatter()
        full.locale = Locale(identifier: "en_US_POSIX")
        full.calendar = calendar
        full.timeZone = calendar.timeZone
        full.dateFormat = "yyyy-MM-dd HH:mm"
        let clock = DateFormatter()
        clock.locale = full.locale
        clock.calendar = calendar
        clock.timeZone = calendar.timeZone
        clock.dateFormat = "HH:mm"
        func span(_ a: Int, _ b: Int) -> String {
            full.string(from: Date(timeIntervalSince1970: Double(a))) + " to "
                + clock.string(from: Date(timeIntervalSince1970: Double(b)))
        }
        var lines = ["ACTIVITY LOG, the last 3 days (local time).", "Saved activities:"]
        lines += saved.isEmpty ? ["- none"]
            : saved.sorted { $0.start < $1.start }.map { "- \(span($0.start, $0.end)) \($0.sport)" }
        lines.append("Raised heart rate with no activity saved (where something may be missing):")
        lines += stretches.isEmpty ? ["- none"] : stretches.map { s in
            var parts = ["- \(span(s.startSec, s.endSec))", "avg \(Int(s.avgBpm.rounded())) bpm", "peak \(s.peakBpm)",
                         s.ticksPerMin < 10 ? "little walking" : (s.ticksPerMin < 35 ? "some walking" : "a lot of walking")]
            if let g = s.motionG { parts.append(g < 0.1 ? "wrist still" : (g < 0.25 ? "wrist moving a little" : "wrist active")) }
            return parts.joined(separator: ", ")
        }
        lines.append("""
        You can add, change or remove activities when the user asks, never on your own. Work out when it was from \
        what they say and the two lists: a stretch above is the likely time. If two could be meant, or none fits, \
        ask. To propose, end the reply with one line per change, after the other special lines:
        Activity: add | <sport> | <yyyy-MM-dd HH:mm> | <end HH:mm>
        Activity: change | <saved start yyyy-MM-dd HH:mm> | <sport> | <start HH:mm> | <end HH:mm>
        Activity: remove | <saved start yyyy-MM-dd HH:mm> | <sport>
        Use plain sport names (Running, Weightlifting, Walking, Housework, Parenting). The user taps the card to \
        save it, so say what you propose, never that it is done. An activity added this way is remembered, and \
        the next stretch like it is added by itself.
        """)
        return lines.joined(separator: "\n")
    }
}
