import XCTest
import Foundation
@testable import Strand

/// The "Activity:" lines among a Coach reply's special lines (`AICoachEngine.parseReply`).
final class CoachActivityReplyTests: XCTestCase {

    func testProposalsLeaveTheTextAndBecomeActions() {
        let reply = AICoachEngine.parseReply("""
        That looks like your cleaning on Monday morning. Tap to add it.
        Activity: add | Housework | 2026-11-02 09:37 | 11:23
        Activity: remove | 2026-11-02 11:49 | Weightlifting
        Replies: Thanks | And the afternoon?
        """)
        XCTAssertEqual(reply.body, "That looks like your cleaning on Monday morning. Tap to add it.")
        XCTAssertEqual(reply.activities.map(\.kind), [.add, .remove])
        XCTAssertEqual(reply.replies, ["Thanks", "And the afternoon?"])
    }

    func testAProposalStillStreamingInIsHidden() {
        for partial in ["Activity:", "Activity: ad", "Activity: add | Run"] {
            let reply = AICoachEngine.parseReply("Here it is.\n" + partial)
            XCTAssertEqual(reply.body, "Here it is.", partial)
            XCTAssertTrue(reply.activities.isEmpty, partial)
        }
    }

    func testAnOrdinarySentenceStays() {
        let reply = AICoachEngine.parseReply("Activity: your steps were high today.")
        XCTAssertEqual(reply.body, "Activity: your steps were high today.")
        XCTAssertTrue(reply.activities.isEmpty)
    }
}
