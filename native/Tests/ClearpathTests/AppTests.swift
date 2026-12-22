import CoreGraphics
@testable import ClearpathCore
import Foundation
import SwiftUI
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
    }

    func testTheAdultListsTileSaysWhenItLastUpdated() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let now = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 21, hour: 0, minute: 30)))
        XCTAssertEqual(SiteRules.adultListLabel(updated: nil, now: now), "Adult list")
        XCTAssertEqual(SiteRules.adultListLabel(updated: now.addingTimeInterval(-60), now: now), "Adult list · updated today")
        // An hour ago can be yesterday: the day counts, not the hours.
        XCTAssertEqual(updateDay(now.addingTimeInterval(-60 * 60), now: now), "yesterday")
        let earlier = now.addingTimeInterval(-19 * 24 * 60 * 60)
        XCTAssertEqual(updateDay(earlier, now: now), earlier.formatted(date: .abbreviated, time: .omitted))
        // A date in the future comes from a clock that was wrong, so it isn't called today.
        let later = now.addingTimeInterval(3 * 24 * 60 * 60)
        XCTAssertEqual(updateDay(later, now: now), later.formatted(date: .abbreviated, time: .omitted))
    }

    @MainActor
    func testBlockingASiteSaysWhatIsBlockedAndWhatIsNot() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = SiteBlockModel(store: RuleStore(directory: folder))
        func add(_ text: String) async -> SiteBlockModel.AddResult? {
            let saved = await model.add(text)
            XCTAssertEqual(saved, model.addResult?.saved, text)
            return model.addResult
        }
        var result = await add("example.net")
        XCTAssertEqual(result, .init(text: "example.net is blocked.", saved: true))
        result = await add("example.org\nexample.com")
        XCTAssertEqual(result, .init(text: "2 sites are blocked.", saved: true))
        // One bad line keeps the field's text and never shows as done.
        result = await add("a.example\nnot_a_domain")
        XCTAssertEqual(result, .init(text: "a.example is blocked. not_a_domain isn’t a domain, so it isn’t blocked.", saved: false))
        result = await add("two_words here_too")
        XCTAssertEqual(result, .init(text: "Not blocked, because these aren’t domains: two_words, here_too.", saved: false))
        result = await add("# a comment")
        XCTAssertEqual(result, .init(text: "Enter a domain such as example.com.", saved: false))
        model.clearAddResult()
        XCTAssertNil(model.addResult)
        XCTAssertEqual(model.rules?.custom, ["a.example", "example.com", "example.net", "example.org"])
    }

    func testCheckASiteOffersRemovalOfTheRuleThatBlocksIt() throws {
        let rules = try rules()
        // One field covers both lists, and the removal names the closest rule and its list.
        XCTAssertEqual(rules.check("shop.example.org").removal, RemovalTarget(domain: "example.org", rule: .custom))
        XCTAssertEqual(rules.check("a.clips.video.test").removal, RemovalTarget(domain: "clips.video.test", rule: .adult))
        XCTAssertNil(rules.check("allowed.test").removal)
        XCTAssertNil(rules.check("example.com").removal)
        XCTAssertNil(rules.check("not a domain").removal)
    }

    func testASiteOnBothListsNamesYourSite() throws {
        // Your sites decide first, so a site on both lists, or a subdomain of one, names your site. Removing
        // your rule wouldn't unblock it, so no removal is offered.
        let rules = SiteRules(try Policy(data: Data(#"""
        {"adult":["adult-site.test"],"custom":["adult-site.test","example.org"],"allow":[]}
        """#.utf8)))
        XCTAssertEqual(rules.check("adult-site.test"),
                       .custom("adult-site.test", rule: "adult-site.test", still: .adult("adult-site.test")))
        XCTAssertEqual(rules.check("a.adult-site.test"),
                       .custom("a.adult-site.test", rule: "adult-site.test", still: .adult("adult-site.test")))
        XCTAssertNil(rules.check("adult-site.test").removal)
        XCTAssertNil(rules.check("a.adult-site.test").removal)
        XCTAssertEqual(rules.check("example.org"), .custom("example.org", rule: "example.org"))
    }

    func testNoRemovalWhenAnotherRuleStillBlocksIt() throws {
        // Removing the closest of your rules doesn't unblock a site that another rule still covers, so the
        // answer says what still blocks it and offers no removal. The adult list is never changed for it.
        let rules = SiteRules(try Policy(data: Data(#"""
        {"adult":["adult-site.test","video.test","shop.example.org","allowed.test"],
         "custom":["adult-site.test","example.org","news.example.org","allowed.test","sub.video.test"],
         "allow":["allowed.test"]}
        """#.utf8)))
        XCTAssertEqual(rules.check("adult-site.test"),
                       .custom("adult-site.test", rule: "adult-site.test", still: .adult("adult-site.test")))
        XCTAssertEqual(rules.check("a.sub.video.test"),
                       .custom("a.sub.video.test", rule: "sub.video.test", still: .adult("video.test")))
        XCTAssertEqual(rules.check("shop.example.org"),
                       .custom("shop.example.org", rule: "example.org", still: .adult("shop.example.org")))
        XCTAssertEqual(rules.check("news.example.org"),
                       .custom("news.example.org", rule: "news.example.org", still: .custom("example.org")))
        // An exception lets the adult rule go, so removing your rule does unblock these.
        XCTAssertEqual(rules.check("allowed.test"), .custom("allowed.test", rule: "allowed.test"))
        XCTAssertEqual(rules.check("example.org"), .custom("example.org", rule: "example.org"))
        for site in ["adult-site.test", "a.sub.video.test", "shop.example.org", "news.example.org"] {
            XCTAssertNil(rules.check(site).removal, site)
        }
        // Removing your rule does unblock these, so it's offered as before.
        XCTAssertEqual(rules.check("allowed.test").removal, RemovalTarget(domain: "allowed.test", rule: .custom))
        XCTAssertEqual(rules.check("example.org").removal, RemovalTarget(domain: "example.org", rule: .custom))

        for site in ["adult-site.test", "a.sub.video.test", "news.example.org"] {
            XCTAssertEqual(rules.check(site).title, "\(site) is blocked")
            XCTAssertEqual(rules.check(site).blocked, true)
        }
        XCTAssertEqual(rules.check("adult-site.test").detail,
                       "It’s one of your sites. It’s also on the adult list, so it stays blocked.")
        XCTAssertEqual(rules.check("a.sub.video.test").detail,
                       "It’s covered by sub.video.test, one of your sites. It’s also covered by video.test on the adult list, so it stays blocked.")
        XCTAssertEqual(rules.check("news.example.org").detail,
                       "It’s one of your sites. It’s also covered by example.org, another of your sites. Remove that first.")
    }

    func testNoRemovalPointsOnlyAtARuleThatCanBeRemoved() throws {
        // When the adult list blocks a site even after all your rules for it are gone, the answer names the
        // adult list rather than a broader site of yours that can't be removed either.
        let rules = SiteRules(try Policy(data: Data(#"""
        {"adult":["example.org"],"custom":["example.org","news.example.org"],"allow":[]}
        """#.utf8)))
        XCTAssertEqual(rules.check("news.example.org"),
                       .custom("news.example.org", rule: "news.example.org", still: .adult("example.org")))
        XCTAssertEqual(rules.check("news.example.org").detail,
                       "It’s one of your sites. It’s also covered by example.org on the adult list, so it stays blocked.")
        XCTAssertNil(rules.check("example.org").removal)
        // Your rule and the adult rule are the same domain, so the rule isn't named twice.
        XCTAssertEqual(rules.check("a.example.org").detail,
                       "It’s covered by example.org, one of your sites. It’s also on the adult list, so it stays blocked.")
    }

    func testCheckASiteSaysWhichRuleBlocksIt() {
        let answers: [(SiteCheck, blocked: Bool?, title: String, detail: String?)] = [
            (.adult("adult-site.test", rule: "adult-site.test"), true, "adult-site.test is blocked", "It’s on the adult list."),
            (.adult("a.video.test", rule: "video.test"), true, "a.video.test is blocked", "It’s covered by video.test on the adult list."),
            (.custom("example.org", rule: "example.org"), true, "example.org is blocked", "It’s one of your sites."),
            (.excepted("ok.test", rule: "ok.test"), false, "ok.test isn’t blocked", "It’s an exception to the adult list."),
            (.excepted("a.ok.test", rule: "ok.test"), false, "a.ok.test isn’t blocked", "It’s covered by ok.test, an exception to the adult list."),
            (.notBlocked("example.com"), false, "example.com isn’t blocked", nil),
            (.invalid, nil, "Enter a domain such as example.com.", nil),
        ]
        for (answer, blocked, title, detail) in answers {
            XCTAssertEqual(answer.blocked, blocked, title)
            XCTAssertEqual(answer.title, title)
            XCTAssertEqual(answer.detail, detail, title)
        }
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

    @MainActor
    func testTheConfirmationHedgesUntilPartnerStatusIsReadAgain() throws {
        func phase(_ status: String) throws -> PartnerModel.Phase {
            let slot = try JSONDecoder().decode(PartnerSlot.self, from: Data(status.utf8))
            let empty = try JSONDecoder().decode(PartnerSlot.self, from: Data(#"{"revision":0,"status":"empty"}"#.utf8))
            return .ready(PartnerStatus(slots: [.primary: slot, .backup: empty],
                                        setup: PartnerSetup(complete: false, solo: false), mail: .sending))
        }
        let accepted = try phase(#"{"email":"a@example.test","revision":2,"status":"accepted"}"#)
        let pending = try phase(#"{"email":"a@example.test","revision":1,"status":"pending"}"#)
        XCTAssertEqual(RemovalConfirmation.partners(accepted, current: true), .accepted)
        XCTAssertEqual(RemovalConfirmation.partners(pending, current: true), .noneAccepted)
        XCTAssertEqual(RemovalConfirmation.partners(.unpaired, current: true), .unpaired)
        // Before the read for this confirmation answers, or when it fails, the line hedges.
        for stale in [accepted, pending, .unpaired, .checking, .unavailable(.unavailableUnreachable)] {
            XCTAssertEqual(RemovalConfirmation.partners(stale, current: false), .unknown)
        }
        XCTAssertEqual(RemovalConfirmation.partners(.unavailable(.unavailableUnreachable), current: true), .unknown)
    }

    @MainActor
    func testARequestMadeDuringARefreshIsSavedNotDropped() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let model = SiteBlockModel(store: RuleStore(directory: folder))
        let added = await model.add("example.net")
        XCTAssertTrue(added)
        let refreshing = Task { await model.refresh(includeRequests: true) }
        await Task.yield()
        await model.requestRemoval("example.net", rule: .custom)
        await refreshing.value
        XCTAssertEqual(model.note?.domain, "example.net")
        XCTAssertEqual(model.note?.text, "Removal requested for example.net. It applies in seven days.")
        XCTAssertEqual(model.requests?.filter { !$0.finished }.map(\.domain), ["example.net"])
    }

    func testCheckASiteTakesTheHostOfAPastedAddress() throws {
        XCTAssertEqual(try rules().check("https://www.adult-site.test/page?x=1"),
                       .adult("www.adult-site.test", rule: "adult-site.test"))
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
        XCTAssertEqual(flow.progress, "Step 1 of 3")
        flow.next(); flow.next(); flow.next()
        XCTAssertEqual(flow.step, .done)
        XCTAssertEqual(flow.progress, "Step 3 of 3")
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

@MainActor
final class SetupFinishTests: XCTestCase {
    private func ready(solo: Bool, complete: Bool = false) throws -> PartnerModel.Phase {
        let empty = try JSONDecoder().decode(PartnerSlot.self, from: Data(#"{"revision":0,"status":"empty"}"#.utf8))
        let pending = try JSONDecoder().decode(PartnerSlot.self,
                                               from: Data(#"{"email":"a@example.test","revision":1,"status":"pending"}"#.utf8))
        return .ready(PartnerStatus(slots: [.primary: solo ? empty : pending, .backup: empty],
                                    setup: PartnerSetup(complete: complete, solo: solo), mail: .sending))
    }

    func testFirstRunNeedsAPartnerOrTheSoloBox() throws {
        XCTAssertEqual(DoneLines.finish(.unpaired, soloAcknowledged: false, partnersShown: true, finishedBefore: false), .wait)
        XCTAssertEqual(DoneLines.finish(.unpaired, soloAcknowledged: true, partnersShown: true, finishedBefore: false), .close)
        XCTAssertEqual(DoneLines.finish(try ready(solo: true), soloAcknowledged: false, partnersShown: true, finishedBefore: false), .wait)
        XCTAssertEqual(DoneLines.finish(try ready(solo: true), soloAcknowledged: true, partnersShown: true, finishedBefore: false),
                       .record(solo: true))
        XCTAssertEqual(DoneLines.finish(try ready(solo: false), soloAcknowledged: false, partnersShown: true, finishedBefore: false),
                       .record(solo: false))
        XCTAssertEqual(DoneLines.finish(try ready(solo: false, complete: true), soloAcknowledged: false, partnersShown: true,
                                        finishedBefore: false), .close)
    }

    func testAPairedMacWhoseServiceCantBeReadRecordsNothing() {
        XCTAssertEqual(DoneLines.finish(.unavailable(.unavailableUnreachable), soloAcknowledged: true, partnersShown: true,
                                        finishedBefore: false), .unavailable(.unavailableUnreachable))
        XCTAssertEqual(DoneLines.finish(.checking, soloAcknowledged: true, partnersShown: true, finishedBefore: false), .wait)
    }

    func testAnUpdateRunWithoutPartnersJustCloses() {
        for phase: PartnerModel.Phase in [.unpaired, .checking, .unavailable(.unavailableUnreachable)] {
            XCTAssertEqual(DoneLines.finish(phase, soloAcknowledged: false, partnersShown: false, finishedBefore: true), .close)
        }
        // Finish partner setup from Settings still records it.
        XCTAssertEqual(DoneLines.finish(.unpaired, soloAcknowledged: false, partnersShown: true, finishedBefore: true), .wait)
    }

    func testTheListLineUsesTheShieldsCondition() {
        XCTAssertTrue(DoneLines.listLoaded(statusPresent: true, report: ProtectionReport(problems: [])))
        XCTAssertFalse(DoneLines.listLoaded(statusPresent: false, report: ProtectionReport(problems: [])))
        XCTAssertFalse(DoneLines.listLoaded(statusPresent: true, report: ProtectionReport(problems: [.communityListMissing])))
        XCTAssertFalse(DoneLines.listLoaded(statusPresent: true, report: ProtectionReport(problems: [.blockListUnreadable])))
    }

    func testSettingsNeverSaysYourSitesAreBlockedWhenTheListCantBeRead() {
        let list = CommunityListStatus(lastSuccess: Date(), sourceVersion: "2026.1221.1200.00")
        for status in [list, nil] {
            XCTAssertEqual(GeneralSettings.listSummary(status, report: ProtectionReport(problems: [.blockListUnreadable])),
                           "Clearpath can’t read your block list, so blocking may be out of date or off.")
            XCTAssertEqual(GeneralSettings.listSummary(status, report: ProtectionReport(problems: [.communityListMissing])),
                           "Only the sites you add are blocked until it loads.")
        }
        XCTAssertEqual(GeneralSettings.listSummary(list, report: ProtectionReport(problems: [])), "Updated today")
    }

    func testUnknownBrowserStatusNeverSkipsTheBrowsersStep() {
        XCTAssertTrue(SetupFlow.browsersNeedAttention([nil, nil]))
        XCTAssertTrue(SetupFlow.browsersNeedAttention([.protected, .checking]))
        XCTAssertTrue(SetupFlow.browsersNeedAttention([.protected, .needsPermission]))
        XCTAssertTrue(SetupFlow.browsersNeedAttention([.denied]))
        XCTAssertFalse(SetupFlow.browsersNeedAttention([.protected, .notRunning, .notInstalled]))
    }
}

final class PanelWordingTests: XCTestCase {
    private let safari = Browser.supported[0], chrome = Browser.supported[1], edge = Browser.supported[3]

    func testTheSentenceNamesTheBrowsersBeingChecked() {
        let on = ProtectionReport(problems: [])
        XCTAssertEqual(PanelSummary.sentence(on, browsers: [safari: .protected, edge: .protected, chrome: .notRunning]),
                       "Safari and Edge are being checked.")
        XCTAssertEqual(PanelSummary.sentence(on, browsers: [safari: .protected]), "Safari is being checked.")
        XCTAssertEqual(PanelSummary.sentence(on, browsers: [safari: .notRunning]), "No supported browser is open.")
    }

    func testTheSentenceCountsWhatNeedsTheUser() {
        func sentence(_ problems: [ProtectionReport.Problem]) -> String? {
            PanelSummary.sentence(ProtectionReport(problems: problems), browsers: [:])
        }
        XCTAssertNil(sentence([.checking(safari)]))
        XCTAssertEqual(sentence([.needsPermission(chrome)]), "One thing needs you.")
        // A browser still being checked isn't something the user can fix.
        XCTAssertEqual(sentence([.needsPermission(chrome), .notKeptRunning, .checking(safari)]), "Two things need you.")
        XCTAssertEqual(sentence((1...12).map { .unsupported("Browser \($0)") }), "12 things need you.")
    }

    func testOnlyACheckedBrowserSaysProtected() {
        XCTAssertEqual(PanelSummary.word(.protected), "Protected")
        let others: [(BrowserStatus?, String)] = [
            (.notRunning, "Not open"), (.notInstalled, "Not installed"), (.checking, "Checking…"), (nil, "Checking…"),
            (.needsPermission, "Not checked"), (.denied, "Not checked"), (.failing("it stopped answering"), "Not checked"),
        ]
        for (status, word) in others { XCTAssertEqual(PanelSummary.word(status), word) }
    }

    func testTheShieldFollowsTheHeadline() {
        XCTAssertEqual(ShieldMark.Mark(ProtectionReport(problems: [])), .on)
        XCTAssertEqual(ShieldMark.Mark(ProtectionReport(problems: [.checking(safari)])), .checking)
        XCTAssertEqual(ShieldMark.Mark(ProtectionReport(problems: [.checking(safari), .notKeptRunning])), .attention)
    }

    func testSettingsOpensTheStepsLeftAfterAPartlyFailedLeave() {
        // Leaving deletes the preferences that say setup is finished, so the steps left come first.
        XCTAssertEqual(SettingsDestination(stepsLeft: true, installed: true, setUp: false), .leaving)
        XCTAssertEqual(SettingsDestination(stepsLeft: true, installed: false, setUp: false), .leaving)
        XCTAssertEqual(SettingsDestination(stepsLeft: false, installed: true, setUp: true), .settings)
        XCTAssertEqual(SettingsDestination(stepsLeft: false, installed: true, setUp: false), .setup)
        XCTAssertEqual(SettingsDestination(stepsLeft: false, installed: false, setUp: true), .setup)
    }
}

#if DEBUG
@MainActor
final class PanelKeysTests: XCTestCase {
    private var folder: URL!

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    }

    override func tearDown() async throws {
        try? FileManager.default.removeItem(at: folder)
    }

    /// The panel, never shown, with its field being edited.
    private func editing(_ model: SiteBlockModel) throws -> (panel: MenuBarPanel, hosting: NSView) {
        let panel = MenuBarPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 500),
                                 styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        panel.isReleasedWhenClosed = false
        let hosting = NSHostingView(rootView: Panel(
            protection: ProtectionModel(showing: ProtectionReport(problems: []), browsers: [:], communityList: nil),
            siteBlocks: model, visibility: PanelVisibility(), openBlockedSites: {}, openPartners: {}, openSettings: {}, quit: nil))
        panel.contentView = hosting
        hosting.layoutSubtreeIfNeeded()
        XCTAssertTrue(panel.makeFirstResponder(try XCTUnwrap(field(hosting))))
        XCTAssertTrue(panel.firstResponder is NSTextView, "the field is being edited")
        return (panel, hosting)
    }

    private func field(_ view: NSView) -> NSTextField? {
        (view as? NSTextField).flatMap { $0.isEditable ? $0 : nil } ?? view.subviews.lazy.compactMap(field).first
    }

    private func press(_ character: String, _ code: UInt16, in panel: NSPanel) throws {
        panel.sendEvent(try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber, context: nil,
            characters: character, charactersIgnoringModifiers: character, isARepeat: false, keyCode: code)))
    }

    func testEscapeClosesThePanelWhileTypingASite() throws {
        let (panel, _) = try editing(SiteBlockModel(store: nil))
        var closed = false
        panel.onClose = { closed = true }
        try press("\u{1b}", 53, in: panel)
        XCTAssertTrue(closed)
    }

    func testTheFieldEmptiesOnceTheSiteIsBlockedAndKeepsWhatIsNotASite() async throws {
        let model = SiteBlockModel(store: RuleStore(directory: folder))
        let (panel, hosting) = try editing(model)
        for (text, left) in [("notasite", "notasite"), ("example.net", ""), ("example.com", "")] {
            let editor = try XCTUnwrap(panel.firstResponder as? NSTextView, "the field stays ready for the next site")
            editor.selectAll(nil)
            editor.insertText(text, replacementRange: editor.selectedRange())
            try press("\r", 36, in: panel)
            for _ in 0..<100 where model.addResult?.text.contains(text) != true || model.busy {
                try await Task.sleep(for: .milliseconds(20))
            }
            try await Task.sleep(for: .milliseconds(200))
            hosting.layoutSubtreeIfNeeded()
            XCTAssertEqual(field(hosting)?.stringValue, left, text)
        }
        XCTAssertEqual(model.rules?.custom, ["example.com", "example.net"])
    }
}
#endif
