import UserNotifications
import XCTest
import PacerCore
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class QuotaRestoredNoticeTests: XCTestCase {
    private func model() throws -> (IslandModel, UserDefaults) {
        let domain = testDefaultsName("quota-restored-notice-tests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defaults.set(true, forKey: "systemNotifications")
        defaults.set(true, forKey: "hideProjects")
        let model = IslandModel(demo: false, demoArguments: nil, defaults: defaults,
                                installation: .init(codexInstalled: false, claudeInstalled: false))
        addTeardownBlock {
            await model.shutdown()
            removeTestDefaults(domain)
        }
        return (model, defaults)
    }
    private func raised(_ id: String) -> IslandNotice {
        IslandNotice(id: id, kind: .quotaRestored, title: "Claude · " + L10n.text("notice.quota_raised"),
                     detail: L10n.text("notice.quota_raised_allowance", "$3900.00", "$1900.00", "$4000.00"))
    }
    private func waitUntil(_ condition: () -> Bool) async {
        _ = try? await TestWait.until(condition)
        XCTAssertTrue(condition(), "The notification did not arrive")
    }

    func testARaisedAllowanceIsDeliveredInFullUnderHideProjectNamesAndFollowsItsOwnSwitch() async throws {
        let (model, defaults) = try model()
        var delivered: [UNNotificationRequest] = []
        model.notifications = NotificationDelivery(defaults: defaults, authorizationStatus: { .authorized }, addRequest: { delivered.append($0) })
        XCTAssertTrue(model.quotaResetNotifications, "On until turned off")
        model.present([raised("claude:quota-restored:allowance:claude:390000")])
        await waitUntil { delivered.count == 1 }
        XCTAssertEqual(delivered.first?.identifier, "pacer-claude:quota-restored:allowance:claude:390000")
        XCTAssertTrue(delivered.first?.content.body.contains("$3900.00") == true, "Quota figures are no project name and are not hidden")
        XCTAssertTrue(delivered.first?.content.body.contains(L10n.text("notice.quota_raised")) == true)

        model.quotaResetNotifications = false
        XCTAssertTrue(defaults.bool(forKey: IslandModel.quotaResetNotificationsKey) == false, "The choice is kept")
        model.present([raised("claude:quota-restored:allowance:claude:395000")])
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(delivered.count, 1, "Off means no notification")
        model.present([IslandNotice(id: "claude:x:y", kind: .lowQuota, title: "t", detail: "d")])
        await waitUntil { delivered.count == 2 }
        XCTAssertEqual(delivered.last?.content.body, L10n.text("notice.body", "t", "d"), "The other notices are not touched by the switch")
    }
}
