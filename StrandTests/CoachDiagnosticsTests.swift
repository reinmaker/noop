import XCTest
import Foundation
@testable import Strand

/// What of the app's state and strap log reaches the Coach (`CoachDiagnostics`).
final class CoachDiagnosticsTests: XCTestCase {

    func testKeysAddressesIdentifiersAndPlacesNeverLeave() {
        let key = "sk-" + "ant-api03-abcdefgh12345678"
        let line = "12:00 error key \(key) from daniel@example.com at AA:BB:CC:DD:EE:FF 192.168.1.20 "
            + "id 123E4567-E89B-12D3-A456-426614174000 WHOOP 4C1594026X frame 0123456789abcdef0123456789abcdef"
        let out = CoachDiagnostics.scrub(line)!
        for secret in [key, "daniel@example.com", "AA:BB:CC:DD:EE:FF", "192.168.1.20",
                       "123E4567-E89B-12D3-A456-426614174000", "4C1594026X", "0123456789abcdef0123456789abcdef"] {
            XCTAssertFalse(out.contains(secret), secret)
        }
        XCTAssertTrue(out.contains("12:00 error"))
        XCTAssertNil(CoachDiagnostics.scrub("route lat=32.0853 lon=34.7818"))
    }

    func testTheExcerptKeepsWhatMattersAndTheLastLinesWithinTheLimit() {
        let noise = (0..<500).map { "line \($0) heart 60" }
        let log = (["01:00 offload error: timeout"] + noise).joined(separator: "\n")
        let out = CoachDiagnostics.excerpt(log)
        XCTAssertTrue(out.contains("offload error"), "a trouble line is kept however old")
        XCTAssertTrue(out.hasSuffix("line 499 heart 60"))
        XCTAssertFalse(out.contains("line 10 heart"), "ordinary old lines are left out")
        XCTAssertLessThan(CoachDiagnostics.excerpt(log, maxChars: 100).count, 101)
    }

    func testTheSummaryOffersTheLogOnlyWhenAllowed() {
        var s = CoachDiagnostics.Summary(version: "12.2.73", lastData: nil, days: [.init(day: "2026-12-05", hours: 20.5)],
                                         autoDetect: true, restingBpm: 50, activeBpm: 92, peakBpm: 120,
                                         minMinutes: 12, logsAllowed: true)
        XCTAssertTrue(CoachDiagnostics.summaryBlock(s).contains("2026-12-05 20.5 h"))
        XCTAssertTrue(CoachDiagnostics.summaryBlock(s).contains("Need: logs"))
        s.logsAllowed = false
        XCTAssertFalse(CoachDiagnostics.summaryBlock(s).contains("Need: logs"))
    }

    func testOnlyAReplyThatOpensWithTheRequestAsksForTheLog() {
        XCTAssertTrue(AICoachEngine.asksForLogs("Need: logs"))
        XCTAssertTrue(AICoachEngine.asksForLogs("**Need: logs.**\n"))
        XCTAssertFalse(AICoachEngine.asksForLogs("You may need: logs of your week."))
        XCTAssertEqual(AICoachEngine.parseReply("Need: lo").body, "")
    }
}
