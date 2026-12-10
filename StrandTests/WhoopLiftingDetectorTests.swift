import XCTest
import Foundation
import StrandAnalytics
@testable import Strand

/// Finding light lifting by its sets (`WhoopLiftingDetector`). Resting heart rate 52 throughout, the wearer's, so a
/// set's peak must reach 105 bpm and the session's highest beat 124.
final class WhoopLiftingDetectorTests: XCTestCase {
    private let t0 = 60_000_000

    private struct Minutes {
        var hr: [(ts: Int, bpm: Int)] = []
        var motion: [Int: Double] = [:]
        var ticks: [Int: Int] = [:]
    }

    /// Minutes `from..<to` after `t0`: every other one a set (mean `rest`, one beat at `set`), the rest at `rest`.
    private func sets(_ from: Int, _ to: Int, rest: Int = 92, set: Int = 126, motion: Double = 0.2, ticks: Int = 20,
                      into data: inout Minutes) {
        for k in from..<to {
            let start = t0 + k * 60
            data.hr += (0..<60).map { s in (ts: start + s, bpm: s == 30 && k % 2 == 0 ? set : rest) }
            data.motion[start / 60] = motion
            data.ticks[start / 60] = ticks
        }
    }

    private func find(_ d: Minutes, excluded: [ClosedRange<Int>] = []) -> [DetectedWorkout] {
        WhoopLiftingDetector.detect(hr: d.hr, restingBpm: 52, excluded: excluded, motion: d.motion, ticks: d.ticks)
    }

    func testSetsWithALowAverageAreASession() throws {
        var d = Minutes()
        sets(0, 36, into: &d)
        let found = find(d)
        XCTAssertEqual(found.count, 1)
        let session = try XCTUnwrap(found.first)
        XCTAssertEqual(session.startSec, t0)
        XCTAssertEqual(session.durationMin, 36)
        XCTAssertEqual(session.peakBpm, 126)
        XCTAssertLessThan(session.avgBpm, 94, "under the exercise detector's bar")
    }

    func testWalkingStillWristAndShallowSetsAreNot() {
        var walking = Minutes(), still = Minutes(), shallow = Minutes(), flat = Minutes(), short = Minutes()
        sets(0, 36, ticks: 80, into: &walking)
        sets(0, 36, motion: 0.02, into: &still)
        sets(0, 36, set: 118, into: &shallow)
        sets(0, 36, rest: 92, set: 100, into: &flat)
        sets(0, 16, into: &short)
        for (name, d) in [("walking", walking), ("still wrist", still), ("peak under 124", shallow),
                          ("no set reaches 105", flat), ("16 minutes", short)] {
            XCTAssertTrue(find(d).isEmpty, name)
        }
    }

    func testASavedActivityOrSleepIsNotReadAgain() {
        var d = Minutes()
        sets(0, 36, into: &d)
        XCTAssertTrue(find(d, excluded: [t0...(t0 + 36 * 60)]).isEmpty)
    }

    func testTheCoolDownBesideASavedActivityIsNotLifting() {
        var d = Minutes()
        sets(0, 30, into: &d)
        // A run saved up to the minute the spikes start: its cool-down.
        let run = (t0 - 40 * 60)...(t0 - 60)
        let after = WhoopLiftingDetector.detect(hr: d.hr, restingBpm: 52, excluded: [], motion: d.motion,
                                                ticks: d.ticks, activities: [run])
        XCTAssertTrue(after.isEmpty, "15 minutes remain past those left out")
        var later = Minutes()
        sets(20, 56, into: &later)
        let apart = WhoopLiftingDetector.detect(hr: later.hr, restingBpm: 52, excluded: [], motion: later.motion,
                                                ticks: later.ticks, activities: [run])
        XCTAssertEqual(apart.map { ($0.startSec - t0) / 60 }, [20], "20 minutes after the run it is its own session")
    }

    func testALongBreakSplitsTwoSessions() {
        var d = Minutes()
        sets(0, 24, into: &d)
        sets(24, 44, rest: 60, set: 66, motion: 0.03, into: &d)
        sets(44, 68, into: &d)
        XCTAssertEqual(find(d).map { ($0.startSec - t0) / 60 }, [0, 44])
    }

    // MARK: - With the exercise detector

    private func bout(_ from: Int, _ to: Int) -> DetectedWorkout {
        DetectedWorkout(startSec: t0 + from * 60, endSec: t0 + to * 60, avgBpm: 109, peakBpm: 143,
                        durationMin: to - from)
    }

    private func combine(_ bouts: [DetectedWorkout], _ lifting: [DetectedWorkout], ticks: [Int: Int] = [:])
        -> (bouts: [DetectedWorkout], liftingStarts: Set<Int>) {
        WhoopLiftingDetector.combine(bouts: bouts, lifting: lifting, ticks: ticks)
    }

    func testAMissedSessionIsAddedAsLifting() {
        let out = combine([bout(200, 230)], [bout(0, 40)])
        XCTAssertEqual(out.bouts.map { ($0.startSec - t0) / 60 }, [0, 200])
        XCTAssertEqual(out.liftingStarts, [t0])
    }

    func testAFragmentTakesTheSessionsStart() {
        // 8 Nov: only the last 23 minutes cleared the exercise bar.
        let out = combine([bout(23, 46)], [bout(0, 47)])
        XCTAssertEqual(out.bouts.count, 1)
        XCTAssertEqual(out.bouts.first?.startSec, t0)
        XCTAssertEqual(out.bouts.first?.durationMin, 47)
        XCTAssertEqual(out.liftingStarts, [t0])
    }

    func testALongBoutANearStartAndWalkingWorkStandAsTheyAre() {
        XCTAssertEqual(combine([bout(21, 69)], [bout(0, 71)]).bouts, [bout(21, 69)], "48 minutes: not a fragment")
        XCTAssertEqual(combine([bout(5, 25)], [bout(0, 40)]).bouts, [bout(5, 25)], "starts only 5 minutes earlier")
        var walking: [Int: Int] = [:]
        for k in 20..<40 { walking[(t0 + k * 60) / 60] = 90 }
        XCTAssertEqual(combine([bout(20, 40)], [bout(0, 40)], ticks: walking).bouts, [bout(20, 40)])
    }

    func testASessionOverTwoBoutsAddsNothing() {
        let out = combine([bout(5, 15), bout(25, 35)], [bout(0, 40)])
        XCTAssertEqual(out.bouts.count, 2)
        XCTAssertTrue(out.liftingStarts.isEmpty)
    }
}
