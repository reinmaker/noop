import Foundation
import StrandAnalytics
import WhoopProtocol
import WhoopStore

/// Yoop: activities the Coach proposes and the wearer taps, and what is learned from them
/// (`UnloggedActivity`): an activity added this way is remembered by its shape, and a later stretch like it is
/// added by itself. One the wearer removes again teaches it not to.
extension Repository {

    /// What came of applying a proposed change.
    enum CoachActivityOutcome: Equatable { case done, alreadySaved, notFound, readOnly, invalid }

    private static let taughtKey = "yoop.taughtActivities"
    private static let learnedAddedKey = "yoop.learnedAddedStarts"
    private static let coachSavedKey = "yoop.coachSavedStarts"
    private static let taughtKept = 60

    /// The shapes learned from the wearer, newest last.
    var taughtActivities: [UnloggedActivity.Taught] {
        get {
            guard let data = UserDefaults.standard.data(forKey: Self.taughtKey) else { return [] }
            return (try? JSONDecoder().decode([UnloggedActivity.Taught].self, from: data)) ?? []
        }
        set {
            let kept = Array(newValue.suffix(Self.taughtKept))
            UserDefaults.standard.set(try? JSONEncoder().encode(kept), forKey: Self.taughtKey)
        }
    }

    /// Starts of the activities added from a learned shape.
    private var learnedAddedStarts: [Int] {
        get { (UserDefaults.standard.array(forKey: Self.learnedAddedKey) as? [Int]) ?? [] }
        set { UserDefaults.standard.set(Array(newValue.suffix(200)), forKey: Self.learnedAddedKey) }
    }

    /// Starts of the activities the wearer saved through the Coach.
    private var coachSavedStarts: [Int] {
        get { (UserDefaults.standard.array(forKey: Self.coachSavedKey) as? [Int]) ?? [] }
        set { UserDefaults.standard.set(Array(newValue.suffix(200)), forKey: Self.coachSavedKey) }
    }

    /// Activities the detector's own passes leave as they are: those saved through the Coach and those added
    /// from a learned shape. Both are usually under the exercise bar, which the re-check would delete them for.
    var activitiesKeptAsSaved: Set<Int> { Set(coachSavedStarts + learnedAddedStarts) }

    // MARK: Signals

    /// Heart rate, strap step ticks and wrist motion a minute over `[from, to]`.
    private func activitySignals(from: Int, to: Int) async
        -> (hr: [(ts: Int, bpm: Int)], ticks: [Int: Int], motion: [Int: Double]) {
        let hr = await hrSamples(from: from, to: to, limit: 400_000).map { (ts: $0.ts, bpm: $0.bpm) }
        var steps: [StepSample] = []
        if let store = await storeHandle() {
            for id in importedReadIds where steps.isEmpty {
                steps = (try? await store.stepSamples(deviceId: id, from: from, to: to, limit: 400_000)) ?? []
            }
        }
        var sums: [Int: (total: Double, count: Int)] = [:]
        for g in await gravitySamplesUnion(from: from, to: to, limit: 400_000) {
            guard let d = g.dynAccel else { continue }
            let e = sums[g.ts / 60] ?? (0, 0)
            sums[g.ts / 60] = (e.total + d, e.count + 1)
        }
        return (hr, UnloggedActivity.ticksByMinute(steps.map { (ts: $0.ts, counter: $0.counter) }),
                sums.mapValues { $0.total / Double($0.count) })
    }

    private func sleepSpans() -> [ClosedRange<Int>] {
        sleeps.map { $0.effectiveStartTs...max($0.effectiveStartTs, $0.endTs) }
    }

    /// The last `days` days for the Coach: saved activities, the raised stretches with nothing saved, and how
    /// to propose a change.
    func coachActivityBlock(days: Int = 3) async -> String {
        let now = Int(Date().timeIntervalSince1970)
        let from = now - days * 86_400
        let signals = await activitySignals(from: from, to: now)
        let saved = await workoutRows(days: days + 1).filter { $0.endTs > from }
        let covered = saved.map { $0.startTs...max($0.startTs, $0.endTs) } + sleepSpans()
        let stretches = UnloggedActivity.stretches(
            hr: signals.hr, ticks: signals.ticks, motion: signals.motion, covered: covered,
            restingBpm: activityRestingBpm, maxBpm: StrainScorer.whoopCurveMaxHR)
        return CoachActivityAction.contextBlock(
            saved: saved.map { (start: $0.startTs, end: $0.endTs, sport: WorkoutSource.displaySport($0.sport)) },
            stretches: stretches)
    }

    // MARK: Applying a proposal

    /// The saved activity starting within two and a half minutes of `date`, the one named `sport` first.
    private func savedActivity(startingNear date: Date, sport: String?) async -> WorkoutRow? {
        let t = Int(date.timeIntervalSince1970)
        let near = await workoutRows(days: 60).filter { abs($0.startTs - t) <= 150 }
        if let sport, let named = near.first(where: {
            WorkoutSource.displaySport($0.sport).caseInsensitiveCompare(sport) == .orderedSame
        }) { return named }
        return near.min { abs($0.startTs - t) < abs($1.startTs - t) }
    }

    /// Whether Yoop may rewrite a row: its own and the wearer's, never an import.
    private static func canEdit(_ row: WorkoutRow) -> Bool {
        let kind = WorkoutSource.classify(row.source)
        return kind == .manual || kind == .detected
    }

    /// Carry out a proposal the wearer tapped.
    func applyCoachActivity(_ action: CoachActivityAction) async -> CoachActivityOutcome {
        switch action.kind {
        case .add:
            guard let sport = action.sport, let start = action.start, let end = action.end,
                  let row = WorkoutSource.buildManualRowFromSpan(start: start, end: end, sport: sport,
                                                                 avgHr: nil, energyKcal: nil) else { return .invalid }
            guard !Self.savedActivityCovers(startSec: row.startTs, endSec: row.endTs,
                                            saved: await workoutRows(days: 60)) else { return .alreadySaved }
            await saveManualWorkout(row)
            coachSavedStarts = coachSavedStarts + [row.startTs]
            await rememberActivity(sport: row.sport, startSec: row.startTs, endSec: row.endTs)
        case .change:
            guard let target = action.target,
                  let old = await savedActivity(startingNear: target, sport: nil) else { return .notFound }
            guard Self.canEdit(old) else { return .readOnly }
            guard let sport = action.sport, let start = action.start, let end = action.end else { return .invalid }
            // Times given to the minute: an end or start inside the same minute is the same one.
            let sameSpan = abs(Int(start.timeIntervalSince1970) - old.startTs) < 60
                && abs(Int(end.timeIntervalSince1970) - old.endTs) < 60
            if sameSpan, WorkoutSource.classify(old.source) == .manual {
                coachSavedStarts = coachSavedStarts + [old.startTs]
                await changeActivityType(old, to: sport)
                await rememberActivity(sport: sport, startSec: old.startTs, endSec: old.endTs)
            } else {
                guard let row = WorkoutSource.buildManualRowFromSpan(start: start, end: end, sport: sport,
                                                                     avgHr: nil, energyKcal: nil) else { return .invalid }
                await saveManualWorkout(row, replacing: old)
                coachSavedStarts = coachSavedStarts + [row.startTs]
                await rememberActivity(sport: row.sport, startSec: row.startTs, endSec: row.endTs)
            }
        case .remove:
            guard let target = action.target,
                  let old = await savedActivity(startingNear: target, sport: action.sport) else { return .notFound }
            guard Self.canEdit(old) else { return .readOnly }
            // So the detector does not put the same bout back.
            dismissDetectedSuggestion(DetectedWorkout(startSec: old.startTs, endSec: old.endTs,
                                                      avgBpm: old.avgHr ?? 0, peakBpm: old.maxHr ?? 0,
                                                      durationMin: (old.endTs - old.startTs) / 60))
            await deleteWorkout(old)
        }
        await refresh()
        return .done
    }

    // MARK: Learning

    /// Remember the shape of an activity the wearer had added or corrected. One the detector would have found by
    /// itself is not kept: learning is for what it misses.
    func rememberActivity(sport: String, startSec: Int, endSec: Int) async {
        let signals = await activitySignals(from: startSec - 60, to: endSec + 60)
        let found = WhoopActivityDetector.detect(hr: signals.hr, restingBpm: activityRestingBpm,
                                                 excluded: [], motion: signals.motion)
        let detectable = found.contains { bout in
            Double(min(bout.endSec, endSec) - max(bout.startSec, startSec)) >= 0.5 * Double(endSec - startSec)
        }
        var taught = taughtActivities.filter { $0.startSec != startSec }
        if !detectable, let shape = UnloggedActivity.shape(
            sport: sport, startSec: startSec, endSec: endSec, hr: signals.hr, ticks: signals.ticks,
            motion: signals.motion) {
            taught.append(shape)
        }
        taughtActivities = taught
    }

    /// The wearer gave an activity another type: what was learned from it follows, and one Yoop had added from a
    /// learned shape now teaches the new type.
    func relearnActivity(startSec: Int, endSec: Int, sport: String) async {
        if taughtActivities.contains(where: { $0.startSec == startSec }) || learnedAddedStarts.contains(startSec) {
            await rememberActivity(sport: sport, startSec: startSec, endSec: endSec)
            // The type is the wearer's now: still left as saved, but removing it no longer says "not this".
            if learnedAddedStarts.contains(startSec) {
                learnedAddedStarts.removeAll { $0 == startSec }
                coachSavedStarts = coachSavedStarts + [startSec]
            }
        }
    }

    /// An activity is being removed. One added from a learned shape teaches that shape is not one; one the wearer
    /// had added themselves is simply forgotten.
    func forgetLearnedActivity(_ row: WorkoutRow) async {
        if learnedAddedStarts.contains(row.startTs) {
            let signals = await activitySignals(from: row.startTs - 60, to: row.endTs + 60)
            if let shape = UnloggedActivity.shape(
                sport: row.sport, startSec: row.startTs, endSec: row.endTs, hr: signals.hr, ticks: signals.ticks,
                motion: signals.motion, wanted: false) {
                taughtActivities = taughtActivities + [shape]
            }
            learnedAddedStarts.removeAll { $0 == row.startTs }
        } else {
            taughtActivities = taughtActivities.filter { $0.startSec != row.startTs || !$0.wanted }
        }
    }

    /// The examples a stretch may be added from. Strength is left out: lifting has its own detector
    /// (`WhoopLiftingDetector`), and a light session's average, steps and wrist motion look like much of an ordinary
    /// afternoon. On 7 Dec 2026 a 21-minute stretch peaking at 104 bpm was added as Weightlifting because it
    /// resembled that day's light session (peak 126).
    nonisolated static func autoAddExamples(_ taught: [UnloggedActivity.Taught]) -> [UnloggedActivity.Taught] {
        taught.filter { !MuscleLoad.isStrength($0.sport) }
    }

    /// Save the stretches of the last two days that are shaped like a learned activity and have ended, under its
    /// type, as Yoop's own guess. Returns whether any was added.
    func addLearnedActivities() async -> Bool {
        let taught = Self.autoAddExamples(taughtActivities)
        guard taught.contains(where: \.wanted) else { return false }
        let now = Int(Date().timeIntervalSince1970)
        let signals = await activitySignals(from: now - 2 * 86_400, to: now)
        let newest = signals.hr.map(\.ts).max() ?? 0
        let saved = await workoutRows(days: 3)
        let covered = saved.map { $0.startTs...max($0.startTs, $0.endTs) } + sleepSpans() + handledActivitySpans
        var added = false
        for stretch in UnloggedActivity.stretches(
            hr: signals.hr, ticks: signals.ticks, motion: signals.motion, covered: covered,
            restingBpm: activityRestingBpm, maxBpm: StrainScorer.whoopCurveMaxHR) {
            guard Self.activityHasSettled(endSec: stretch.endSec, now: now, newestSample: newest,
                                          settleSec: Self.activityAddSettleSec),
                  let sport = UnloggedActivity.match(stretch, in: taught),
                  !Self.savedActivityCovers(startSec: stretch.startSec, endSec: stretch.endSec,
                                            saved: await workoutRows(days: 3)) else { continue }
            let bout = DetectedWorkout(startSec: stretch.startSec, endSec: stretch.endSec,
                                       avgBpm: Int(stretch.avgBpm.rounded()), peakBpm: stretch.peakBpm,
                                       durationMin: stretch.minutes)
            dismissDetectedSuggestion(bout)
            guard await saveDetectedWorkout(bout, sport: sport) else { continue }
            markAutoTyped(bout.startSec)
            learnedAddedStarts = learnedAddedStarts + [bout.startSec]
            WhoopNotifications.activityAdded(sport: sport, durationMin: bout.durationMin,
                                             startSec: bout.startSec, endSec: bout.endSec)
            added = true
        }
        return added
    }
}
