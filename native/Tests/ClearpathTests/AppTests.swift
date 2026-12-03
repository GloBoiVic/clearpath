import CoreGraphics
@testable import ClearpathCore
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

final class BlockedSitesTests: XCTestCase {
    private func rules() throws -> SiteRules {
        SiteRules(try Policy(data: Data(#"""
        {"adult":["adult-site.test","video.test","clips.video.test","allowed.test"],
         "custom":["example.org","example.net"],
         "allow":["allowed.test"]}
        """#.utf8)))
    }

    func testTheAdultListIsACountOfActiveRules() throws {
        let rules = try rules()
        XCTAssertEqual(rules.activeAdultCount, 3, "a rule under an exception isn't active")
        XCTAssertEqual(rules.custom, ["example.net", "example.org"])
        XCTAssertEqual(rules.allow, ["allowed.test"])
    }

    func testCheckASiteAnswersInTheOrderTabsAreDecided() throws {
        let rules = try rules()
        XCTAssertEqual(rules.check("adult-site.test"), .adult("adult-site.test", rule: "adult-site.test"))
        XCTAssertEqual(rules.check(" WWW.Adult-Site.test "), .adult("www.adult-site.test", rule: "adult-site.test"))
        // The closest rule is the one a removal request names.
        XCTAssertEqual(rules.check("a.clips.video.test"), .adult("a.clips.video.test", rule: "clips.video.test"))
        XCTAssertEqual(rules.check("shop.example.org"), .custom("shop.example.org", rule: "example.org"))
        XCTAssertEqual(rules.check("allowed.test"), .excepted("allowed.test", rule: "allowed.test"))
        XCTAssertEqual(rules.check("example.com"), .notBlocked("example.com"))
        XCTAssertEqual(rules.check("not a domain"), .invalid)
        XCTAssertEqual(rules.check("https://example.com/"), .invalid)
    }

    func testCheckASiteSaysWhichRuleBlocksIt() {
        XCTAssertEqual(SiteCheck.adult("adult-site.test", rule: "adult-site.test").message,
                       "adult-site.test is on the adult list.")
        XCTAssertEqual(SiteCheck.adult("a.video.test", rule: "video.test").message,
                       "a.video.test is blocked by video.test on the adult list.")
        XCTAssertEqual(SiteCheck.custom("example.org", rule: "example.org").message, "example.org is one of your sites.")
        XCTAssertEqual(SiteCheck.notBlocked("example.com").message, "example.com isn’t blocked.")
    }

    func testTheConfirmationSaysWhatHappensNext() {
        XCTAssertEqual(RemovalConfirmation.title("example.net"), "Request removal of example.net?")
        XCTAssertEqual(RemovalConfirmation.message(.unpaired), "It’s unblocked in 7 days.")
        XCTAssertEqual(RemovalConfirmation.message(.accepted),
                       "Your partners are emailed the site’s name and decide. With no answer, it’s unblocked after 7 days.")
        XCTAssertEqual(RemovalConfirmation.message(.noneAccepted),
                       "No partner has accepted yet, so nobody is emailed. It’s unblocked after 7 days.")
        XCTAssertTrue(RemovalConfirmation.message(.unknown).hasPrefix("If you have partners"))
    }
}

@MainActor
final class SetupFlowTests: XCTestCase {
    func testFirstRunShowsEveryStepNotYetDone() {
        XCTAssertEqual(SetupFlow.steps(installDone: false, browsersNeedAttention: false, finishedBefore: false, partnersOnly: false),
                       [.install, .browsers, .sites, .partners, .done])
        XCTAssertEqual(SetupFlow.steps(installDone: true, browsersNeedAttention: false, finishedBefore: false, partnersOnly: false),
                       [.browsers, .sites, .partners, .done])
    }

    func testAfterAnUpdateOnlyWhatNeedsSomethingIsShown() {
        XCTAssertEqual(SetupFlow.steps(installDone: true, browsersNeedAttention: false, finishedBefore: true, partnersOnly: false),
                       [.done])
        XCTAssertEqual(SetupFlow.steps(installDone: false, browsersNeedAttention: true, finishedBefore: true, partnersOnly: false),
                       [.install, .browsers, .done])
    }

    func testFinishPartnerSetupShowsPartnersAndDone() {
        XCTAssertEqual(SetupFlow.steps(installDone: false, browsersNeedAttention: true, finishedBefore: false, partnersOnly: true),
                       [.partners, .done])
    }

    func testTheStepCountMovesWithBackAndContinue() {
        let flow = SetupFlow(steps: [.browsers, .sites, .done])
        XCTAssertFalse(flow.canGoBack)
        flow.next(); flow.next(); flow.next()
        XCTAssertEqual(flow.step, .done)
        flow.back()
        XCTAssertEqual(flow.step, .sites)
        XCTAssertEqual(SetupFlow(steps: []).steps, [.done])
    }
}

@MainActor
final class DoneLinesTests: XCTestCase {
    private func status(_ slots: String, mail: PartnerMail = .sending, complete: Bool = false) throws -> PartnerModel.Phase {
        let decoded = try JSONDecoder().decode([String: PartnerSlot].self, from: Data(slots.utf8))
        var roles: [PartnerRole: PartnerSlot] = [:]
        for role in PartnerRole.allCases { roles[role] = decoded[role.rawValue] }
        return .ready(PartnerStatus(slots: roles, setup: PartnerSetup(complete: complete, solo: false), mail: mail))
    }

    private let empty = #"{"revision":0,"status":"empty"}"#

    func testThePartnerLineNeverClaimsMoreThanTheServiceSays() throws {
        let file = PartnerServiceProcess.root.appendingPathComponent("clearpath/partner-copy.json")
        let copy = try XCTUnwrap(PartnerCopy(data: try Data(contentsOf: file)))
        let pending = #"{"email":"alex@example.test","revision":1,"status":"pending"}"#
        XCTAssertEqual(DoneLines.partner(try status(#"{"primary":\#(pending),"backup":\#(empty)}"#), solo: false, copy: copy),
                       .init(text: "Invitation sent to alex@example.test", done: true))
        // While the service's email isn't going out, the invitation isn't sent yet.
        XCTAssertEqual(DoneLines.partner(try status(#"{"primary":\#(pending),"backup":\#(empty)}"#, mail: .failing),
                                         solo: false, copy: copy),
                       .init(text: "The invitation to alex@example.test is waiting to be sent", done: false))
        let accepted = #"{"email":"sam@example.test","revision":2,"status":"accepted"}"#
        XCTAssertEqual(DoneLines.partner(try status(#"{"primary":\#(pending),"backup":\#(accepted)}"#), solo: false, copy: copy),
                       .init(text: "sam@example.test accepted", done: true))
        XCTAssertNil(DoneLines.partner(try status(#"{"primary":\#(empty),"backup":\#(empty)}"#), solo: false, copy: copy))
        XCTAssertEqual(DoneLines.partner(.unpaired, solo: true, copy: copy)?.text, "Continuing without a partner")
        XCTAssertNil(DoneLines.partner(.unpaired, solo: false, copy: copy))
    }

    func testTheRemovalLineFollowsThePairing() {
        XCTAssertEqual(DoneLines.removal(paired: false, copy: nil), "Removing a block now takes 7 days.")
        XCTAssertTrue(DoneLines.removal(paired: true, copy: nil).contains("partner approval or a 7-day wait"))
    }
}
