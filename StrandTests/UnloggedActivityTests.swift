import XCTest
import Foundation
@testable import Strand

/// Raised stretches with nothing saved and what is learned from the ones the wearer had to add
/// (`UnloggedActivity`). The shapes in the matching tests are the wearer's own, from the strap's record of
/// 17 Oct and 2 Nov 2026 (a day of cleaning and lifting things).
final class UnloggedActivityTests: XCTestCase {
    private let t0 = 60_000_000

    /// One beat a second at `bpm` over minutes `from..<to` counted from `t0`.
    private func beats(_ from: Int, _ to: Int, _ bpm: Int) -> [(ts: Int, bpm: Int)] {
        (from * 60..<to * 60).map { (ts: t0 + $0, bpm: bpm) }
    }

    private func find(_ hr: [(ts: Int, bpm: Int)], covered: [ClosedRange<Int>] = []) -> [UnloggedActivity.Stretch] {
        UnloggedActivity.stretches(hr: hr, ticks: [:], motion: [:], covered: covered, restingBpm: 50, maxBpm: 190)
    }

    // MARK: - Stretches

    func testARaisedStretchRunsThroughAShortBreakAndStopsAtALongOne() {
        let hr = beats(0, 20, 95) + beats(20, 24, 70) + beats(24, 40, 95) + beats(40, 50, 70) + beats(50, 65, 95)
        let found = find(hr)
        XCTAssertEqual(found.map { ($0.startSec - t0) / 60 }, [0, 50])
        XCTAssertEqual(found.map(\.minutes), [40, 15])
        XCTAssertEqual(found.first?.peakBpm, 95)
    }

    func testBelowTheBarAndTooShortAreNotListed() {
        XCTAssertTrue(find(beats(0, 60, 84)).isEmpty, "84 is under 50 + 25 % of 140")
        XCTAssertTrue(find(beats(0, 9, 110)).isEmpty)
        XCTAssertEqual(find(beats(0, 10, 85)).count, 1)
    }

    func testASavedActivityBreaksAStretchAndIsNeverRunThrough() {
        let saved = (t0 + 20 * 60)...(t0 + 22 * 60)
        let found = find(beats(0, 45, 95), covered: [saved])
        XCTAssertEqual(found.map(\.minutes), [20, 22])
    }

    func testStepTicksAreCountedAndAResetIsDropped() {
        let ticks = UnloggedActivity.ticksByMinute([
            (ts: 600, counter: 65_530), (ts: 601, counter: 4), (ts: 602, counter: 6), (ts: 603, counter: 40_000),
            (ts: 700, counter: 40_100),
        ])
        XCTAssertEqual(ticks[10], 12, "10 across the wrap and 2 more; the jump of 39 994 in a second is not walking")
        XCTAssertNil(ticks[11], "samples more than a minute apart say nothing")
    }

    // MARK: - Learning

    private func taught(_ avg: Double, _ ticks: Double, _ motion: Double, _ minutes: Int,
                        sport: String = "Housework", wanted: Bool = true) -> UnloggedActivity.Taught {
        .init(sport: sport, startSec: t0, avgBpm: avg, ticksPerMin: ticks, motionG: motion, minutes: minutes,
              wanted: wanted)
    }

    private func stretch(_ avg: Double, _ ticks: Double, _ motion: Double, _ minutes: Int) -> UnloggedActivity.Stretch {
        .init(startSec: t0, endSec: t0 + minutes * 60, avgBpm: avg, peakBpm: Int(avg) + 20, ticksPerMin: ticks,
              motionG: motion)
    }

    /// The morning of cleaning on 2 Nov: 106 min at 92 bpm, 46 ticks a minute, 0.31 g.
    private var cleaning: UnloggedActivity.Taught { taught(92.1, 46.3, 0.31, 106) }

    func testCleaningLearnedOnceIsFoundAgain() {
        XCTAssertEqual(UnloggedActivity.match(stretch(93.3, 42.1, 0.38, 134), in: [cleaning]), "Housework",
                       "that afternoon")
        XCTAssertEqual(UnloggedActivity.match(stretch(91.9, 33.4, 0.20, 109), in: [cleaning]), "Housework",
                       "17 Oct")
    }

    func testOtherShapesAreLeftAlone() {
        XCTAssertNil(UnloggedActivity.match(stretch(96.0, 14.4, 0.10, 128), in: [cleaning]), "a still evening")
        XCTAssertNil(UnloggedActivity.match(stretch(104.9, 35.9, 0.20, 143), in: [cleaning]), "a much harder one")
        XCTAssertNil(UnloggedActivity.match(stretch(92, 46, 0.31, 40), in: [cleaning]), "under half the length")
    }

    func testAShortStretchIsNeverAddedByItself() {
        let short = taught(92, 46, 0.3, 24)
        XCTAssertNil(UnloggedActivity.match(stretch(92, 46, 0.3, 15), in: [short]))
        XCTAssertEqual(UnloggedActivity.match(stretch(92, 46, 0.3, 20), in: [short]), "Housework")
    }

    func testTheNearestExampleDecidesAndARemovedOneSaysNo() {
        let parenting = taught(88, 20, 0.15, 60, sport: "Parenting")
        XCTAssertEqual(UnloggedActivity.match(stretch(89, 21, 0.16, 60), in: [cleaning, parenting]), "Parenting")
        let removed = taught(93, 43, 0.37, 120, wanted: false)
        XCTAssertNil(UnloggedActivity.match(stretch(93.3, 42.1, 0.38, 134), in: [cleaning, removed]))
        XCTAssertNil(UnloggedActivity.match(stretch(93, 43, 0.37, 120), in: []))
    }

    func testAShapeNeedsHeartRateOverHalfOfIt() throws {
        let hr = beats(0, 30, 95)
        let shape = try XCTUnwrap(UnloggedActivity.shape(sport: "Housework", startSec: t0, endSec: t0 + 3_600,
                                                         hr: hr, ticks: [t0 / 60: 600], motion: [t0 / 60: 0.4]))
        XCTAssertEqual(shape.avgBpm, 95, accuracy: 1e-9)
        XCTAssertEqual(shape.ticksPerMin, 10, accuracy: 1e-9)
        XCTAssertEqual(shape.motionG ?? 0, 0.4, accuracy: 1e-9)
        XCTAssertEqual(shape.minutes, 60)
        XCTAssertNil(UnloggedActivity.shape(sport: "Housework", startSec: t0, endSec: t0 + 7_200,
                                            hr: hr, ticks: [:], motion: [:]))
    }
}
