import Foundation

/// Yoop: the Coach as the app's improvement agent. When the wearer says something in Yoop measures or shows
/// wrong, or the figures show a gap, the Coach notes a concrete upgrade on an "Improve:" line. The notes stay on
/// the device; the wearer reads them under Coach > App suggestions and shares them with whoever builds Yoop.
struct CoachImprovement: Codable, Identifiable, Equatable {
    enum Category: String, Codable, CaseIterable {
        case accuracy = "Accuracy"
        case experience = "Experience"

        static func parse(_ raw: String) -> Category {
            raw.lowercased().contains("accura") ? .accuracy : .experience
        }
    }

    var id = UUID()
    var category: Category
    var title: String
    var detail: String
    var date = Date()

    /// Parse the text after "Improve:": `<Accuracy|Experience> | <short title> | <what happened and the upgrade>`.
    static func parse(_ rest: String) -> CoachImprovement? {
        let fields = rest.split(separator: "|").map {
            $0.trimmingCharacters(in: CharacterSet(charactersIn: "\"*`").union(.whitespaces))
        }
        guard fields.count >= 3, !fields[1].isEmpty, !fields[2].isEmpty else { return nil }
        return CoachImprovement(category: .parse(fields[0]), title: fields[1],
                                detail: fields.dropFirst(2).joined(separator: " "))
    }

    /// What the figures say about where Yoop may be falling short.
    struct Signals: Equatable {
        /// Of the last 14 nights, those with no sleep recorded.
        var nightsWithoutSleep = 0
        /// Of the last 14 days' strength sessions, those with no effort rating (their muscle load is a guess).
        var unratedStrength = 0
        /// Activity shapes learned from the wearer's own additions.
        var learnedShapes = 0
        var version = ""
    }

    /// The block the Coach reads: its second job, the signals and what it has already noted.
    static func contextBlock(signals: Signals, noted: [CoachImprovement]) -> String {
        var lines = ["APP IMPROVEMENT. You are also Yoop's improvement agent (Yoop version \(signals.version))."]
        lines.append("Signals: \(signals.nightsWithoutSleep) of the last 14 nights have no sleep recorded; "
            + "\(signals.unratedStrength) strength sessions in 14 days have no effort rating; "
            + "\(signals.learnedShapes) activity shapes learned from the user's own additions.")
        if !noted.isEmpty {
            lines.append("Already noted, do not repeat: " + noted.map(\.title).joined(separator: "; "))
        }
        lines.append("""
        When the user says something in the app is measured or shown wrong or is awkward to use, or a signal \
        points to an accuracy gap that matters to their question, note one concrete upgrade by ending the reply \
        with:
        Improve: <Accuracy|Experience> | <short title> | <what happened, with the day and figures, and the change \
        that would fix it>
        At most one per reply, only something a developer could check. When asked what Yoop should improve, answer \
        from the signals, the data and what is already noted, in order of how much each would change what the user \
        sees. Never claim a change has been made: you can note it, not build it.
        """)
        return lines.joined(separator: "\n")
    }

    /// The notes as plain text to send to whoever builds Yoop, newest first.
    static func export(_ items: [CoachImprovement], version: String) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd"
        let lines = items.sorted { $0.date > $1.date }.map {
            "- [\($0.category.rawValue)] \($0.title) (\(f.string(from: $0.date)))\n  \($0.detail)"
        }
        return (["Yoop \(version): suggested upgrades"] + lines).joined(separator: "\n")
    }
}

/// The notes, persisted as JSON in UserDefaults (device-local, like the Coach's memory).
@MainActor
final class CoachImprovementStore: ObservableObject {
    static let shared = CoachImprovementStore()

    private static let key = "coach.improvements.v1"
    private static let kept = 60

    @Published private(set) var items: [CoachImprovement] = []

    private init() {
        if let data = UserDefaults.standard.data(forKey: Self.key),
           let decoded = try? JSONDecoder().decode([CoachImprovement].self, from: data) {
            items = decoded
        }
    }

    func add(_ note: CoachImprovement) {
        // Restating a note updates it; one copy per title.
        if let i = items.firstIndex(where: { $0.title.caseInsensitiveCompare(note.title) == .orderedSame }) {
            items[i].detail = note.detail
            items[i].category = note.category
        } else {
            items = Array(([note] + items).prefix(Self.kept))
        }
        save()
    }

    func remove(_ id: CoachImprovement.ID) {
        items.removeAll { $0.id == id }
        save()
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            UserDefaults.standard.set(data, forKey: Self.key)
        }
    }
}
