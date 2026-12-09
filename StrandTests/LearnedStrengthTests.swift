import XCTest
@testable import Strand

/// Learned shapes never add strength sessions by themselves (`Repository.autoAddExamples`).
final class LearnedStrengthTests: XCTestCase {

    private func example(_ sport: String) -> UnloggedActivity.Taught {
        .init(sport: sport, startSec: 0, avgBpm: 81, ticksPerMin: 26, motionG: 0.2, minutes: 40)
    }

    func testStrengthExamplesAreLeftOutAndOthersKept() {
        let kept = Repository.autoAddExamples([example("Weightlifting"), example("Housework"), example("Parenting")])
        XCTAssertEqual(kept.map(\.sport), ["Housework", "Parenting"])
    }

    func testTheSevenDecemberStretchIsNotAdded() {
        // 17:26 to 17:47: 87 bpm, 17 ticks a minute, 0.24 g, against the 14:20 session the wearer had saved.
        let stretch = UnloggedActivity.Stretch(startSec: 0, endSec: 21 * 60, avgBpm: 87, peakBpm: 104,
                                               ticksPerMin: 17, motionG: 0.24)
        let taught = [example("Weightlifting")]
        XCTAssertEqual(UnloggedActivity.match(stretch, in: taught), "Weightlifting", "what happened")
        XCTAssertNil(UnloggedActivity.match(stretch, in: Repository.autoAddExamples(taught)))
    }
}
