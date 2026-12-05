import Foundation

/// Yoop: stretches of raised heart rate with no activity saved over them, and the match of one against the
/// activities the wearer had to add by hand.
///
/// The detector's bar (`WhoopActivityDetector`) is set for exercise; housework, carrying a child or a slow walk
/// sit under it, so they are never added. The Coach reads these stretches to work out when something happened,
/// and an activity added from one is remembered by its shape (heart rate, steps and wrist movement a minute,
/// length). A later stretch of the same shape is then added by itself.
///
/// Pure, so tests pin it on the wearer's own days.
enum UnloggedActivity {

    /// A stretch of raised heart rate.
    struct Stretch: Equatable {
        let startSec: Int
        let endSec: Int
        let avgBpm: Double
        let peakBpm: Int
        /// Strap step-counter ticks a minute (about half as many steps).
        let ticksPerMin: Double
        /// Mean gravity-removed wrist motion in g, nil without gravity samples.
        let motionG: Double?
        var minutes: Int { (endSec - startSec) / 60 }
    }

    /// The shape of an activity the wearer added (or, `wanted` false, one they removed).
    struct Taught: Codable, Equatable {
        let sport: String
        let startSec: Int
        let avgBpm: Double
        let ticksPerMin: Double
        let motionG: Double?
        let minutes: Int
        var wanted: Bool = true
    }

    /// A minute counts at this share of heart-rate reserve or more (rest 50 and a maximum of 190: 85 bpm).
    static let reserveShare = 0.25
    /// Minutes under the bar a stretch runs through.
    static let maxGapMinutes = 5
    /// The shortest stretch listed.
    static let minMinutes = 10
    /// The shortest stretch added by itself.
    static let minAddMinutes = 20
    /// A stretch is added by itself only when it lasts at least this share of the example it matches.
    static let minLengthShare = 0.5
    static let heartTolerance = 8.0
    static let ticksTolerance = 10.0
    static let ticksToleranceShare = 0.35
    static let motionTolerance = 0.08
    static let motionToleranceShare = 0.4

    /// More counter ticks than this a second is a reset or a bad record, not walking (a run is about 3).
    static let maxTicksPerSecond = 20

    /// Strap step-counter ticks per minute index (`ts / 60`): positive differences of the u16 counter between
    /// samples no more than a minute apart; a jump faster than `maxTicksPerSecond` is dropped.
    static func ticksByMinute(_ samples: [(ts: Int, counter: Int)]) -> [Int: Int] {
        var out: [Int: Int] = [:]
        let sorted = samples.sorted { $0.ts < $1.ts }
        for (a, b) in zip(sorted, sorted.dropFirst()) where b.ts - a.ts <= 60 {
            let delta = (b.counter - a.counter) & 0xFFFF
            if delta > 0, delta <= maxTicksPerSecond * max(1, b.ts - a.ts) { out[b.ts / 60, default: 0] += delta }
        }
        return out
    }

    /// Every stretch of `minMinutes` or more in `hr` that no `covered` span (saved activities, sleep) touches.
    /// `motion` is mean wrist motion per minute index, `ticks` from `ticksByMinute`.
    static func stretches(hr: [(ts: Int, bpm: Int)], ticks: [Int: Int], motion: [Int: Double],
                          covered: [ClosedRange<Int>], restingBpm: Int, maxBpm: Double) -> [Stretch] {
        var sums: [Int: (total: Int, count: Int, peak: Int)] = [:]
        for s in hr where s.bpm >= 30 && s.bpm <= 220 {
            let m = s.ts / 60
            let e = sums[m] ?? (0, 0, 0)
            sums[m] = (e.total + s.bpm, e.count + 1, max(e.peak, s.bpm))
        }
        let rest = Double(restingBpm)
        let bar = rest + reserveShare * max(1, maxBpm - rest)
        func isCovered(_ m: Int) -> Bool {
            let from = m * 60, to = from + 59
            return covered.contains { $0.lowerBound <= to && $0.upperBound >= from }
        }
        let active = sums.keys.filter { m in
            !isCovered(m) && Double(sums[m]!.total) / Double(sums[m]!.count) >= bar
        }.sorted()

        var out: [Stretch] = []
        var i = 0
        while i < active.count {
            let first = active[i]
            var last = first
            // Run on through short gaps, never through a saved activity or sleep.
            while i + 1 < active.count, active[i + 1] - last <= maxGapMinutes + 1,
                  !(last + 1..<active[i + 1]).contains(where: isCovered) {
                i += 1
                last = active[i]
            }
            i += 1
            guard last - first + 1 >= minMinutes else { continue }
            let span = first...last
            let beats = span.compactMap { sums[$0] }
            let count = beats.reduce(0) { $0 + $1.count }
            guard count > 0 else { continue }
            let moved = span.compactMap { motion[$0] }
            out.append(Stretch(
                startSec: first * 60, endSec: (last + 1) * 60,
                avgBpm: Double(beats.reduce(0) { $0 + $1.total }) / Double(count),
                peakBpm: beats.map(\.peak).max() ?? 0,
                ticksPerMin: Double(span.reduce(0) { $0 + (ticks[$1] ?? 0) }) / Double(last - first + 1),
                motionG: moved.isEmpty ? nil : moved.reduce(0, +) / Double(moved.count)))
        }
        return out
    }

    /// The shape of `[startSec, endSec)` as an example to learn from, nil unless heart rate covers at least
    /// half of its minutes.
    static func shape(sport: String, startSec: Int, endSec: Int, hr: [(ts: Int, bpm: Int)], ticks: [Int: Int],
                      motion: [Int: Double], wanted: Bool = true) -> Taught? {
        guard endSec - startSec >= 60 else { return nil }
        let span = (startSec / 60)...((endSec - 1) / 60)
        let beats = hr.filter { $0.ts >= startSec && $0.ts < endSec && $0.bpm >= 30 && $0.bpm <= 220 }
        let covered = Set(beats.map { $0.ts / 60 }).count
        guard !beats.isEmpty, covered * 2 >= span.count else { return nil }
        let moved = span.compactMap { motion[$0] }
        return Taught(sport: sport, startSec: startSec,
                      avgBpm: Double(beats.reduce(0) { $0 + $1.bpm }) / Double(beats.count),
                      ticksPerMin: Double(span.reduce(0) { $0 + (ticks[$1] ?? 0) }) / Double(span.count),
                      motionG: moved.isEmpty ? nil : moved.reduce(0, +) / Double(moved.count),
                      minutes: (endSec - startSec) / 60, wanted: wanted)
    }

    /// How far a stretch is from an example, in units of the tolerances (each at most 1 for a match), nil when
    /// it is not one: too short for it, or heart rate, steps or wrist motion outside the tolerance.
    static func distance(_ s: Stretch, _ ex: Taught) -> Double? {
        guard s.minutes >= minAddMinutes, Double(s.minutes) >= minLengthShare * Double(ex.minutes) else { return nil }
        let heart = abs(s.avgBpm - ex.avgBpm) / heartTolerance
        let steps = abs(s.ticksPerMin - ex.ticksPerMin) / max(ticksTolerance, ticksToleranceShare * ex.ticksPerMin)
        var moving = 0.0
        if let a = s.motionG, let b = ex.motionG {
            moving = abs(a - b) / max(motionTolerance, motionToleranceShare * b)
        }
        guard heart <= 1, steps <= 1, moving <= 1 else { return nil }
        return heart + steps + moving
    }

    /// The sport to add `stretch` as: that of the nearest matching example, nil when none matches or the nearest
    /// is one the wearer removed.
    static func match(_ stretch: Stretch, in taught: [Taught]) -> String? {
        let near = taught.compactMap { ex in distance(stretch, ex).map { (ex: ex, d: $0) } }
            .min { $0.d < $1.d }
        guard let near, near.ex.wanted else { return nil }
        return near.ex.sport
    }
}
