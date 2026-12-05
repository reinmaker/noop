import XCTest
import Foundation
@testable import Strand

/// The Coach's app-improvement notes (`CoachImprovement`) and the "Improve:" line among a reply's special lines.
final class CoachImprovementTests: XCTestCase {

    func testALineBecomesANoteAndLeavesTheText() {
        let reply = AICoachEngine.parseReply("""
        I noted it for the app.
        Improve: Accuracy | Run named Tennis | 22 Oct 18:20, 43 min at 170 bpm was typed Tennis; use step cadence.
        Replies: Thanks | What else?
        """)
        XCTAssertEqual(reply.body, "I noted it for the app.")
        XCTAssertEqual(reply.improvements.map(\.category), [.accuracy])
        XCTAssertEqual(reply.improvements.first?.title, "Run named Tennis")
        XCTAssertEqual(reply.improvements.first?.detail,
                       "22 Oct 18:20, 43 min at 170 bpm was typed Tennis; use step cadence.")
    }

    func testAnIncompleteLineIsNoNote() {
        XCTAssertNil(CoachImprovement.parse(" Accuracy | only a title"))
        XCTAssertNil(CoachImprovement.parse(" Accuracy |  | no title"))
        XCTAssertEqual(CoachImprovement.parse("layout | A | B")?.category, .experience)
    }

    func testAPartialLineIsHiddenAndAnOrdinarySentenceStays() {
        XCTAssertEqual(AICoachEngine.parseReply("Noted.\nImprove: Accu").body, "Noted.")
        XCTAssertEqual(AICoachEngine.parseReply("Improve: sleep before midnight.").body,
                       "Improve: sleep before midnight.")
    }

    func testTheBlockCarriesTheSignalsAndWhatIsAlreadyNoted() {
        let noted = CoachImprovement(category: .experience, title: "Journal too long", detail: "Ask fewer.")
        let block = CoachImprovement.contextBlock(
            signals: .init(nightsWithoutSleep: 3, unratedStrength: 2, learnedShapes: 1, version: "12.2.73"),
            noted: [noted])
        XCTAssertTrue(block.contains("Yoop version 12.2.73"))
        XCTAssertTrue(block.contains("3 of the last 14 nights have no sleep recorded"))
        XCTAssertTrue(block.contains("2 strength sessions in 14 days have no effort rating"))
        XCTAssertTrue(block.contains("Already noted, do not repeat: Journal too long"))
        XCTAssertTrue(block.contains("Never claim a change has been made"))
    }

    func testTheExportListsNewestFirst() {
        let old = CoachImprovement(category: .accuracy, title: "Old", detail: "one",
                                   date: Date(timeIntervalSince1970: 1_790_000_000))
        let new = CoachImprovement(category: .experience, title: "New", detail: "two",
                                   date: Date(timeIntervalSince1970: 1_795_000_000))
        let text = CoachImprovement.export([old, new], version: "12.2.73")
        XCTAssertTrue(text.hasPrefix("Yoop 12.2.73: suggested upgrades"))
        XCTAssertLessThan(text.range(of: "New")!.lowerBound, text.range(of: "Old")!.lowerBound)
    }
}
