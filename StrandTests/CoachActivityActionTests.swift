import XCTest
import Foundation
@testable import Strand

/// The Coach's "Activity:" lines (`CoachActivityAction`) and the activity block it is told about.
final class CoachActivityActionTests: XCTestCase {
    private var cal: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }

    private func at(_ day: Int, _ h: Int, _ m: Int) -> Date {
        cal.date(from: DateComponents(year: 2026, month: 11, day: day, hour: h, minute: m))!
    }

    private func parse(_ s: String) -> CoachActivityAction? { CoachActivityAction.parse(s, calendar: cal) }

    func testAddWithAClockEnd() {
        XCTAssertEqual(parse(" add | housework | 2026-11-02 09:37 | 11:23 "),
                       CoachActivityAction(kind: .add, sport: "Housework", start: at(2, 9, 37), end: at(2, 11, 23)))
    }

    func testAnEndPastMidnightIsTheNextDay() {
        XCTAssertEqual(parse("add | Parenting | 2026-11-02 23:30 | 00:20")?.end, at(3, 0, 20))
    }

    func testTheCatalogSpellsASportItKnows() {
        XCTAssertEqual(parse("add | running | 2026-11-02 20:20 | 20:55")?.sport, "Running")
    }

    func testChangeNamesTheSavedActivityAndItsNewShape() {
        XCTAssertEqual(parse("change | 2026-11-02 20:21 | Running | 20:21 | 21:10"),
                       CoachActivityAction(kind: .change, target: at(2, 20, 21), sport: "Running",
                                           start: at(2, 20, 21), end: at(2, 21, 10)))
    }

    func testRemoveWithAndWithoutTheSport() {
        XCTAssertEqual(parse("remove | 2026-11-02 11:49 | Weightlifting"),
                       CoachActivityAction(kind: .remove, target: at(2, 11, 49), sport: "Weightlifting"))
        XCTAssertEqual(parse("remove | 2026-11-02 11:49"),
                       CoachActivityAction(kind: .remove, target: at(2, 11, 49)))
    }

    func testAnythingIncompleteOrImpossibleIsNoAction() {
        XCTAssertNil(parse("add | Running | 2026-11-02 20:20"))
        XCTAssertNil(parse("add | Running | yesterday | 20:55"))
        XCTAssertNil(parse("add |  | 2026-11-02 20:20 | 20:55"))
        XCTAssertNil(parse("add | Running | 2026-11-02 08:00 | 07:00"), "23 hours is past the longest")
        XCTAssertNil(parse("add | Running | 2026-11-02 20:20 | 25:00"))
        XCTAssertNil(parse("log | Running"))
        XCTAssertNil(parse("it was a good day"))
    }

    func testTheBlockListsWhatIsSavedAndWhatMayBeMissing() {
        let start = Int(at(2, 9, 37).timeIntervalSince1970)
        let block = CoachActivityAction.contextBlock(
            saved: [(start: Int(at(2, 22, 3).timeIntervalSince1970), end: Int(at(2, 22, 59).timeIntervalSince1970),
                     sport: "Weightlifting")],
            stretches: [.init(startSec: start, endSec: start + 106 * 60, avgBpm: 92.1, peakBpm: 112,
                              ticksPerMin: 46, motionG: 0.31)],
            calendar: cal)
        XCTAssertTrue(block.contains("- 2026-11-02 22:03 to 22:59 Weightlifting"))
        XCTAssertTrue(block.contains("- 2026-11-02 09:37 to 11:23, avg 92 bpm, peak 112, a lot of walking, wrist active"))
        XCTAssertTrue(block.contains("Activity: add | <sport> | <yyyy-MM-dd HH:mm> | <end HH:mm>"))
        XCTAssertTrue(block.contains("never on your own"))
    }

    func testAnEmptyLogSaysSo() {
        let block = CoachActivityAction.contextBlock(saved: [], stretches: [], calendar: cal)
        XCTAssertEqual(block.components(separatedBy: "- none").count, 3)
    }
}
