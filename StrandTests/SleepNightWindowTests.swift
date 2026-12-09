import XCTest
import WhoopStore
@testable import Strand

/// A past day's night for its SLEEP row on Home (`SleepModel.nightWindow(_:wakeDay:)`).
final class SleepNightWindowTests: XCTestCase {

    private func at(_ day: Int, _ hour: Int, _ minute: Int = 0) -> Int {
        Int(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: day, hour: hour,
                                                       minute: minute))!.timeIntervalSince1970)
    }

    private func record(_ start: Int, _ end: Int) -> CachedSleepSession {
        CachedSleepSession(startTs: start, endTs: end, efficiency: nil, restingHr: nil, avgHrv: nil, stagesJSON: nil)
    }

    private var sleeps: [CachedSleepSession] {
        [record(at(6, 0), at(6, 8)),
         record(at(7, 1), at(7, 6)), record(at(7, 7), at(7, 9, 8)),
         record(at(8, 2), at(8, 9, 30))]
    }

    func testThePastDaysOwnNightIsReturned() {
        let night = SleepModel.nightWindow(sleeps, wakeDay: "2026-12-06")
        XCTAssertEqual(night?.start, at(6, 0))
        XCTAssertEqual(night?.end, at(6, 8))
    }

    func testANightSplitByAWakeRunsFromItsFirstRecordToItsLast() {
        let night = SleepModel.nightWindow(sleeps, wakeDay: "2026-12-07")
        XCTAssertEqual(night?.start, at(7, 1))
        XCTAssertEqual(night?.end, at(7, 9, 8))
    }

    func testADayWithNoNightHasNoTimes() {
        XCTAssertNil(SleepModel.nightWindow(sleeps, wakeDay: "2026-12-01"))
        XCTAssertNil(SleepModel.nightWindow([], wakeDay: "2026-12-07"))
    }
}
