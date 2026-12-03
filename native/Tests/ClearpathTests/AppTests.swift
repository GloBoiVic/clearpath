import CoreGraphics
import ClearpathCore
import Foundation
import ClearpathBrowser
import XCTest
@testable import Clearpath

final class PanelPlacementTests: XCTestCase {
    // Screen visible frame 1512 x 945 under a 37 pt menu bar; panel 320 x 360; icon 24 x 37 in the bar.
    private let screen = CGRect(x: 0, y: 0, width: 1512, height: 945)
    private let panel = CGSize(width: 320, height: 360)

    private func origin(_ x: CGFloat, screen: CGRect? = nil) -> CGPoint {
        panelOrigin(icon: CGRect(x: x, y: 945, width: 24, height: 37), panel: panel, screen: screen ?? self.screen)
    }

    func testHangsBelowTheMenuBarAndExtendsRightFromTheIcon() {
        XCTAssertEqual(origin(900), CGPoint(x: 900, y: 945 - 360))
    }

    func testFlipsLeftWhenTheIconIsNearTheRightEdge() {
        // 1300 + 320 would pass 1512, so the panel's right edge meets the icon's right edge (1324).
        XCTAssertEqual(origin(1300), CGPoint(x: 1324 - 320, y: 585))
    }

    func testStaysOnScreenAtTheVeryEdge() {
        let x = origin(1490).x
        XCTAssertLessThanOrEqual(x + 320, 1512)
        XCTAssertGreaterThanOrEqual(x, 0)
    }

    func testFollowsTheIconOntoASecondScreen() {
        XCTAssertEqual(origin(1700, screen: CGRect(x: 1512, y: 0, width: 1512, height: 945)), CGPoint(x: 1700, y: 585))
    }
}

final class UninstallConfirmationTests: XCTestCase {
    func testOnlyTheExactSentenceHeldForSixtySecondsAllowsUninstall() {
        let start = ContinuousClock().now
        let sentence = "I understand I am removing Clearpath"
        var confirmation = UninstallConfirmation()
        XCTAssertEqual(confirmation.sentence, sentence)
        confirmation.update(sentence + " ", at: start)
        XCTAssertFalse(confirmation.allowsAuthorization(at: start + .seconds(120)))
        confirmation.update(sentence, at: start)
        XCTAssertEqual(confirmation.secondsRemaining(at: start), 60)
        XCTAssertFalse(confirmation.allowsAuthorization(at: start + .milliseconds(59999)))
        XCTAssertEqual(confirmation.secondsRemaining(at: start + .milliseconds(59999)), 1)
        XCTAssertTrue(confirmation.allowsAuthorization(at: start + .seconds(60)))
        confirmation.update(sentence.lowercased(), at: start + .seconds(61))
        XCTAssertFalse(confirmation.allowsAuthorization(at: start + .seconds(120)))
        confirmation.update(sentence, at: start + .seconds(62))
        XCTAssertFalse(confirmation.allowsAuthorization(at: start + .seconds(121)))
        XCTAssertTrue(confirmation.allowsAuthorization(at: start + .seconds(122)))
    }

    func testTheButtonCarriesTheCountdown() {
        let start = ContinuousClock().now
        var confirmation = UninstallConfirmation()
        XCTAssertEqual(confirmation.buttonTitle(at: start), "Uninstall now")
        confirmation.update(confirmation.sentence, at: start)
        XCTAssertEqual(confirmation.buttonTitle(at: start), "Uninstall now (60 s)")
        XCTAssertEqual(confirmation.buttonTitle(at: start + .milliseconds(18500)), "Uninstall now (42 s)")
        XCTAssertEqual(confirmation.buttonTitle(at: start + .seconds(60)), "Uninstall now")
        confirmation.update("I understand", at: start + .seconds(61))
        XCTAssertEqual(confirmation.buttonTitle(at: start + .seconds(61)), "Uninstall now")
    }
}

final class CheckInContentTests: XCTestCase {
    func testReportsCompleteOnlyWhenTheShieldSaysProtectionIsOn() {
        XCTAssertTrue(PartnerCheckIns.complete(ProtectionReport(problems: [])))
        let incomplete: [[ProtectionReport.Problem]] = [
            Browser.supported.map { .checking($0) },
            [.needsPermission(Browser.supported[0])],
            [.denied(Browser.supported[0])],
            [.notChecking(Browser.supported[0], "it stopped answering")],
            [.unsupported("Firefox")],
            [.browsersUnknown],
            [.communityListMissing],
            [.blockListUnreadable],
            [.appIncomplete],
        ]
        for problems in incomplete {
            XCTAssertFalse(PartnerCheckIns.complete(ProtectionReport(problems: problems)), "\(problems)")
        }
    }
}

final class PartnerActionsTests: XCTestCase {
    private func slot(_ json: String) throws -> PartnerSlot {
        try JSONDecoder().decode(PartnerSlot.self, from: Data(json.utf8))
    }

    func testEachSlotOffersOneTask() throws {
        let empty = PartnerActions(try slot(#"{"revision":0,"status":"empty"}"#))
        XCTAssertEqual(empty.sheet, .invite)
        XCTAssertFalse(empty.resend)

        let pending = PartnerActions(try slot(#"{"email":"a@example.test","revision":1,"status":"pending"}"#))
        XCTAssertEqual(pending.sheet, .replace)
        XCTAssertTrue(pending.resend)

        // An invitation from an approved change can only be resent or changed through approval.
        let approved = PartnerActions(try slot(#"{"email":"a@example.test","revision":1,"status":"pending","approved":true}"#))
        XCTAssertEqual(approved.sheet, .change)
        XCTAssertTrue(approved.resend)

        let expired = PartnerActions(try slot(#"{"email":"a@example.test","revision":1,"status":"expired"}"#))
        XCTAssertEqual(expired.sheet, .invite)
        XCTAssertFalse(expired.resend)

        let accepted = PartnerActions(try slot(#"{"email":"a@example.test","revision":2,"status":"accepted"}"#))
        XCTAssertEqual(accepted.sheet, .change)
        XCTAssertFalse(accepted.resend)

        let approvedExpired = PartnerActions(try slot(#"{"email":"a@example.test","revision":1,"status":"expired","approved":true}"#))
        XCTAssertEqual(approvedExpired.sheet, .change)
        XCTAssertTrue(approvedExpired.resend)

        let denied = PartnerActions(try slot(
            #"{"email":"a@example.test","revision":3,"status":"accepted","change":{"email":"b@example.test","outcome":"denied"}}"#))
        XCTAssertEqual(denied.sheet, .change)
    }

    func testAPendingChangeOffersNothing() throws {
        for change in [#"{"email":"b@example.test","outcome":"pending"}"#, #"{"remove":true,"outcome":"pending"}"#] {
            let actions = PartnerActions(try slot(
                #"{"email":"a@example.test","revision":3,"status":"accepted","change":"# + change + "}"))
            XCTAssertNil(actions.sheet)
            XCTAssertFalse(actions.resend)
        }
    }
}

final class PartnerTaskTests: XCTestCase {
    private func slot(_ json: String) throws -> PartnerSlot {
        try JSONDecoder().decode(PartnerSlot.self, from: Data(json.utf8))
    }

    func testTheTaskTheUserOpenedDecidesTheRequest() {
        XCTAssertTrue(PartnerActions.Sheet.change.requestsChange)
        XCTAssertFalse(PartnerActions.Sheet.invite.requestsChange)
        XCTAssertFalse(PartnerActions.Sheet.replace.requestsChange)
    }

    func testRemovalIsOfferedForEveryPartnerWhoChangesThroughApproval() throws {
        let accepted = try slot(#"{"email":"a@example.test","revision":2,"status":"accepted"}"#)
        let approvedPending = try slot(#"{"email":"a@example.test","revision":3,"status":"pending","approved":true}"#)
        let approvedExpired = try slot(#"{"email":"a@example.test","revision":3,"status":"expired","approved":true}"#)
        let pending = try slot(#"{"email":"a@example.test","revision":1,"status":"pending"}"#)
        for locked in [accepted, approvedPending, approvedExpired] {
            XCTAssertTrue(PartnerActions.Sheet.change.offersRemoval(locked))
        }
        XCTAssertFalse(PartnerActions.Sheet.replace.offersRemoval(pending))
        XCTAssertFalse(PartnerActions.Sheet.change.offersRemoval(pending))
    }

    func testAnOpenedTaskKeepsTheSlotItWasOpenedFor() throws {
        let shown = try slot(#"{"email":"a@example.test","revision":1,"status":"pending"}"#)
        let opened = PartnerActions.Opened(kind: .replace, slot: shown)
        XCTAssertEqual(opened.slot, shown)
        XCTAssertEqual(opened.kind, .replace)
    }
}
