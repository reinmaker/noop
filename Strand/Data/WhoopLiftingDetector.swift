import Foundation
import StrandAnalytics

/// Yoop: finds weightlifting, which `WhoopActivityDetector` misses when the session is light. Lifting does not
/// hold heart rate up; it spikes with each set and falls back, so its average sits under the exercise bar (the
/// wearer's 7 Dec 2026 session averaged 81 bpm and peaked at 126). So this looks for the sets: minutes whose
/// heart rate reaches a share of the reserve while the wrist moves, close enough together, with few steps.
///
/// Fitted on the wearer's own 51 days (16 Oct to 7 Dec 2026) and 15 lifting sessions: the exercise detector
/// found 10 of them, this with it 13, and added 5 stretches over those days that matched no saved activity. It
/// still misses very light sessions (a peak under about half the reserve). Pure, so tests pin it.
enum WhoopLiftingDetector {
    /// A minute counts toward a set's edges at this share of heart-rate reserve with the wrist moving.
    static let edgeShare = 0.24
    /// An effort minute: its highest beat reaches this share, its mean is at least `edgeShare - 0.04`.
    static let effortPeakShare = 0.38
    static let motionG = 0.08
    /// Effort minutes further apart than this are two sessions.
    static let maxGapMinutes = 8
    /// How far the warm-up and the last rest are grown at each end.
    static let edgeMinutes = 8
    static let minMinutes = 20
    static let maxMinutes = 180
    /// Effort minutes as a share of the session.
    static let minEffortShare = 0.35
    static let minMeanShare = 0.20
    /// The session's highest beat reaches this share.
    static let minPeakShare = 0.52
    /// Strap step ticks a minute at most: walking work runs above it.
    static let maxTicksPerMin = 48.0
    /// A short bout of the exercise detector (under `widenUnderMinutes`: a fragment, as on 8 Nov when only the
    /// last 23 minutes of a session cleared its bar) is widened to a lifting session that holds it, when the session
    /// starts at least this much earlier and holds this share of the bout. A longer bout stands as it is.
    static let widenLeadMinutes = 10
    static let widenHeldShare = 0.8
    static let widenUnderMinutes = 40
    /// Minutes either side of a saved activity that are not read: a run's or a game's cool-down has the spikes,
    /// the moving wrist and the few steps of lifting. On the wearer's days it was added as Weightlifting right
    /// after runs (22 Oct, 9 Nov) and tennis (12 Nov).
    static let besideActivityMinutes = 15

    /// `motion` and `ticks` are per minute index (`ts / 60`); `excluded` are sleeps, and `activities` the saved
    /// activities, left out with `besideActivityMinutes` on each side.
    static func detect(hr: [(ts: Int, bpm: Int)], restingBpm: Int, excluded: [ClosedRange<Int>],
                       motion: [Int: Double], ticks: [Int: Int],
                       activities: [ClosedRange<Int>] = []) -> [DetectedWorkout] {
        var sums: [Int: (total: Int, count: Int, peak: Int)] = [:]
        for s in hr where s.bpm >= 30 && s.bpm <= 220 {
            let m = s.ts / 60
            let e = sums[m] ?? (0, 0, 0)
            sums[m] = (e.total + s.bpm, e.count + 1, max(e.peak, s.bpm))
        }
        let rest = Double(restingBpm)
        let reserve = max(1, StrainScorer.whoopCurveMaxHR - rest)
        func share(_ bpm: Double) -> Double { (bpm - rest) / reserve }
        func mean(_ m: Int) -> Double { sums[m].map { share(Double($0.total) / Double($0.count)) } ?? -1 }
        var blocked = Set<Int>()
        let beside = besideActivityMinutes * 60
        let padded = activities.map { ($0.lowerBound - beside)...($0.upperBound + beside) }
        for range in excluded + padded where range.upperBound >= range.lowerBound {
            for m in (range.lowerBound / 60)...(range.upperBound / 60) { blocked.insert(m) }
        }
        func open(_ m: Int) -> Bool { sums[m] != nil && !blocked.contains(m) && (motion[m] ?? 0) >= motionG }

        let efforts = sums.keys.filter { m in
            open(m) && share(Double(sums[m]!.peak)) >= effortPeakShare && mean(m) >= edgeShare - 0.04
        }.sorted()

        var out: [DetectedWorkout] = []
        var i = 0
        while i < efforts.count {
            let first = efforts[i]
            var last = first, count = 1
            while i + 1 < efforts.count, efforts[i + 1] - last <= maxGapMinutes {
                i += 1
                last = efforts[i]
                count += 1
            }
            i += 1
            var start = first
            while open(start - 1), mean(start - 1) >= edgeShare, first - start < edgeMinutes { start -= 1 }
            var end = last + 1
            while open(end), mean(end) >= edgeShare, end - last < edgeMinutes { end += 1 }
            let length = end - start
            guard length >= minMinutes, length <= maxMinutes else { continue }
            let minutes = (start..<end).filter { sums[$0] != nil }
            guard Double(minutes.count) >= 0.7 * Double(length),
                  Double(count) >= minEffortShare * Double(length),
                  minutes.reduce(0.0, { $0 + mean($1) }) / Double(minutes.count) >= minMeanShare else { continue }
            let beats = minutes.compactMap { sums[$0] }
            let peak = beats.map(\.peak).max() ?? 0
            guard share(Double(peak)) >= minPeakShare,
                  Double((start..<end).reduce(0) { $0 + (ticks[$1] ?? 0) }) / Double(length) <= maxTicksPerMin
            else { continue }
            let total = beats.reduce(0) { $0 + $1.total }, n = beats.reduce(0) { $0 + $1.count }
            out.append(DetectedWorkout(startSec: start * 60, endSec: end * 60,
                                       avgBpm: Int((Double(total) / Double(max(1, n))).rounded()),
                                       peakBpm: peak, durationMin: length))
        }
        return out
    }

    /// The exercise detector's bouts with the lifting sessions it missed: a session that touches none of them is
    /// added; one that holds a single short bout and starts well before it takes that bout's place. Returns the
    /// bouts, oldest first, and the starts of those that are lifting.
    static func combine(bouts: [DetectedWorkout], lifting: [DetectedWorkout], ticks: [Int: Int])
        -> (bouts: [DetectedWorkout], liftingStarts: Set<Int>) {
        var out = bouts
        var starts = Set<Int>()
        for session in lifting {
            let hits = out.indices.filter { out[$0].startSec < session.endSec && session.startSec < out[$0].endSec }
            if hits.isEmpty {
                out.append(session)
                starts.insert(session.startSec)
                continue
            }
            guard hits.count == 1 else { continue }
            let bout = out[hits[0]]
            let held = min(bout.endSec, session.endSec) - max(bout.startSec, session.startSec)
            let minutes = (bout.startSec / 60)..<max(bout.startSec / 60 + 1, bout.endSec / 60)
            let walking = Double(minutes.reduce(0) { $0 + (ticks[$1] ?? 0) }) / Double(minutes.count)
            guard bout.endSec - bout.startSec < widenUnderMinutes * 60,
                  Double(held) >= widenHeldShare * Double(bout.endSec - bout.startSec),
                  bout.startSec - session.startSec >= widenLeadMinutes * 60, walking <= maxTicksPerMin
            else { continue }
            let end = max(bout.endSec, session.endSec)
            out[hits[0]] = DetectedWorkout(startSec: session.startSec, endSec: end,
                                           avgBpm: session.avgBpm, peakBpm: max(bout.peakBpm, session.peakBpm),
                                           durationMin: (end - session.startSec) / 60)
            starts.insert(session.startSec)
        }
        return (out.sorted { $0.startSec < $1.startSec }, starts)
    }
}
