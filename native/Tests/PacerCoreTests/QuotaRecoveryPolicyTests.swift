import Foundation
import XCTest
@testable import PacerCore

final class QuotaRecoveryPolicyTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private func window(_ round: Date, used: Double) -> QuotaWindow {
        QuotaWindow(id: "codex/primary", usedPercent: used, durationMinutes: 300, resetsAt: round)
    }
    private func round(_ hours: Double) -> Date { now.addingTimeInterval(hours * 3600) }
    private func snapshot(_ windows: [QuotaWindow], at: Date, scope: String? = "account") -> QuotaSnapshot {
        QuotaSnapshot(buckets: [QuotaBucket(id: "codex", name: nil, plan: nil, windows: windows, credits: nil)],
                      capturedAt: at, accountScope: scope, resetCredits: nil)
    }
    private func allowance(used: Double, limit: Double, at: Date, scope: String? = "relay") -> QuotaSnapshot {
        QuotaSnapshot(buckets: [.allowance(.init(used: used, limit: limit), id: "claude")], capturedAt: at, accountScope: scope, resetCredits: nil)
    }

    func testAWindowThatMovesOnToANewerRoundWithMoreLeftIsNewsOnce() {
        var policy = QuotaRecoveryPolicy()
        XCTAssertTrue(policy.notices(snapshot([window(round(1), used: 88)], at: now), at: now).isEmpty, "The first reading is a silent baseline")
        XCTAssertTrue(policy.notices(snapshot([window(round(1), used: 92)], at: now), at: now).isEmpty, "The same round draining is not news")
        let notices = policy.notices(snapshot([window(round(6), used: 0)], at: round(5)), at: round(5))
        XCTAssertEqual(notices.count, 1)
        XCTAssertEqual(notices.first?.kind, .quotaRestored)
        XCTAssertEqual(notices.first?.title, L10n.text("notice.quota_reset"))
        XCTAssertEqual(notices.first?.detail, L10n.text("notice.quota_reset_window", window(round(6), used: 0).label, 100, 8))
        XCTAssertEqual(notices.first?.id, "quota-restored:codex/primary:" + String(Int(round(6).timeIntervalSince1970 / 60)), "The id names the window and its round")
        XCTAssertTrue(policy.notices(snapshot([window(round(6), used: 0)], at: round(5)), at: round(5)).isEmpty, "The same round again is not news")
        XCTAssertTrue(policy.notices(snapshot([window(round(6), used: 4)], at: round(6)), at: round(6)).isEmpty)
    }

    /// Codex stops listing a window once it is used up. The last reading Pacer
    /// has of it must still be the one the next round is compared with.
    func testAWindowTheServiceStopsListingWhileUsedUpIsRememberedUntilItComesBack() {
        var policy = QuotaRecoveryPolicy()
        _ = policy.notices(snapshot([window(round(1), used: 97)], at: now), at: now)
        XCTAssertTrue(policy.notices(snapshot([], at: round(0.3)), at: round(0.3)).isEmpty, "Used up: the reading lists no window")
        XCTAssertTrue(policy.notices(snapshot([window(round(1), used: 100)], at: round(0.5)), at: round(0.5)).isEmpty)
        XCTAssertTrue(policy.notices(snapshot([], at: round(0.8)), at: round(0.8)).isEmpty)
        let notices = policy.notices(snapshot([window(round(6), used: 2)], at: round(1)), at: round(1))
        XCTAssertEqual(notices.count, 1, "The window is back on a later round with 96 points more")
        XCTAssertEqual(notices.first?.kind, .quotaRestored)
        XCTAssertEqual(notices.first?.detail, L10n.text("notice.quota_reset_window", window(round(6), used: 2).label, 98, 0))
        // Listed again after a gap on the round already announced: not news.
        XCTAssertTrue(policy.notices(snapshot([], at: round(6.5)), at: round(6.5)).isEmpty)
        XCTAssertTrue(policy.notices(snapshot([window(round(6), used: 40)], at: round(7)), at: round(7)).isEmpty)
    }

    /// A reading without an account identity keeps what Pacer knows; a different one starts over.
    func testAMissingIdentityKeepsTheBaselineAndAnotherAccountStartsOver() {
        var policy = QuotaRecoveryPolicy()
        _ = policy.notices(snapshot([window(round(1), used: 96)], at: now, scope: "first"), at: now)
        XCTAssertTrue(policy.notices(snapshot([window(round(1), used: 99)], at: round(0.2), scope: nil), at: round(0.2)).isEmpty)
        XCTAssertEqual(policy.notices(snapshot([window(round(6), used: 0)], at: round(1), scope: "first"), at: round(1)).count, 1)
        _ = policy.notices(snapshot([window(round(6), used: 98)], at: round(5), scope: "first"), at: round(5))
        XCTAssertTrue(policy.notices(snapshot([window(round(11), used: 0)], at: round(10), scope: "second"), at: round(10)).isEmpty,
                      "Another account's first reading is a baseline")
    }

    func testARoundThatStartedFromPlentyStaysQuiet() {
        var policy = QuotaRecoveryPolicy()
        _ = policy.notices(snapshot([window(round(1), used: 30)], at: now), at: now)
        XCTAssertTrue(policy.notices(snapshot([window(round(6), used: 0)], at: round(5)), at: round(5)).isEmpty,
                      "70% was left before: the refresh changes nothing for the user")
        XCTAssertTrue(policy.notices(snapshot([window(round(6), used: 55)], at: round(6)), at: round(6)).isEmpty)
        XCTAssertEqual(policy.notices(snapshot([window(round(11), used: 0)], at: round(10)), at: round(10)).count, 1,
                       "45% was left before: the refresh is news")
    }

    func testSmallGainsLateAnswersAndStaleReadingsAreNotNews() {
        var policy = QuotaRecoveryPolicy()
        _ = policy.notices(snapshot([window(round(1), used: 92)], at: now), at: now)
        XCTAssertTrue(policy.notices(snapshot([window(round(6), used: 90)], at: round(5)), at: round(5)).isEmpty, "Two points back is not a refresh")
        _ = policy.notices(snapshot([window(round(6), used: 95)], at: round(6)), at: round(6))
        XCTAssertTrue(policy.notices(snapshot([window(round(1), used: 0)], at: round(6)), at: round(6)).isEmpty, "A late answer from the old round")
        XCTAssertTrue(policy.notices(snapshot([window(round(6), used: 96)], at: round(7)), at: round(7)).isEmpty, "And the new one again")
        XCTAssertTrue(policy.notices(snapshot([window(round(11), used: 0)], at: round(7)), at: round(12)).isEmpty, "A stale reading updates nothing")
        XCTAssertEqual(policy.notices(snapshot([window(round(11), used: 0)], at: round(12)), at: round(12)).count, 1)
    }

    func testAnotherAccountOrRelayStartsOver() {
        var policy = QuotaRecoveryPolicy()
        _ = policy.notices(snapshot([window(round(1), used: 90)], at: now), at: now)
        XCTAssertEqual(policy.notices(snapshot([window(round(6), used: 0)], at: round(5)), at: round(5)).count, 1)
        XCTAssertTrue(policy.notices(snapshot([window(round(6), used: 0)], at: round(5), scope: "other"), at: round(5)).isEmpty,
                      "A new account's first reading is a baseline")
        _ = policy.notices(snapshot([window(round(6), used: 90)], at: round(6), scope: "other"), at: round(6))
        XCTAssertEqual(policy.notices(snapshot([window(round(11), used: 0)], at: round(10), scope: "other"), at: round(10)).count, 1)
        XCTAssertTrue(policy.notices(snapshot([window(round(11), used: 0)], at: round(10)), at: round(10)).isEmpty,
                      "Back on the first account, the switch itself is a new baseline")
    }

    func testAnAllowanceAnnouncesWhatCameBack() {
        var policy = QuotaRecoveryPolicy()
        XCTAssertTrue(policy.notices(allowance(used: 2029.86, limit: 4000, at: now), at: now).isEmpty, "The first reading is a baseline")
        XCTAssertTrue(policy.notices(allowance(used: 2100, limit: 4000, at: now), at: now).isEmpty, "Spending is not news")
        let notices = policy.notices(allowance(used: 100, limit: 4000, at: now), at: now)
        XCTAssertEqual(notices.count, 1); XCTAssertEqual(notices.first?.kind, .quotaRestored)
        XCTAssertEqual(notices.first?.title, L10n.text("notice.quota_raised"))
        XCTAssertEqual(notices.first?.detail, L10n.text("notice.quota_raised_allowance", "$3900.00", "$1900.00", "$4000.00"))
        XCTAssertTrue(policy.notices(allowance(used: 100, limit: 4000, at: now), at: now).isEmpty, "The same amount again")
        XCTAssertTrue(policy.notices(allowance(used: 130, limit: 4000, at: now), at: now).isEmpty)
        XCTAssertTrue(policy.notices(allowance(used: 125.5, limit: 4000, at: now), at: now).isEmpty, "$4.50 back is below the 1% line")
        XCTAssertTrue(policy.notices(allowance(used: 95, limit: 4000, at: now), at: now).isEmpty, "So is $30.50")
        XCTAssertEqual(policy.notices(allowance(used: 50, limit: 4000, at: now), at: now).count, 1, "$45 is above the line, $40")
        _ = policy.notices(allowance(used: 3900, limit: 4000, at: now), at: now)
        let raised = policy.notices(allowance(used: 4955, limit: 5055, at: now), at: now)
        XCTAssertEqual(raised.count, 1, "A higher limit is news even when what is left did not move")
        XCTAssertEqual(raised.first?.detail, L10n.text("notice.quota_raised_allowance", "$100.00", "$100.00", "$5055.00"))
        XCTAssertTrue(policy.notices(allowance(used: 100, limit: 4000, at: now, scope: "other-relay"), at: now).isEmpty, "Another relay starts over")
    }
}
