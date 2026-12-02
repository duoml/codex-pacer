import AppKit
import SwiftUI
import XCTest
import PacerCore
@testable import PacerIsland
import PacerTestSupport

/// Opt-in, like the other QA renders: with `PACER_UI_QA_OUTPUT` set, draws the
/// Notifications page to a PNG so a change to its rows can be looked at.
@MainActor
final class NotificationsPaneRenderTests: XCTestCase {
    func testRenderTheNotificationsPageForQA() async throws {
        guard let path = ProcessInfo.processInfo.environment["PACER_UI_QA_OUTPUT"] else { throw XCTSkip("opt-in render") }
        let domain = testDefaultsName("notifications-pane-render")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defaults.set(true, forKey: "systemNotifications")
        let model = IslandModel(demo: false, demoArguments: nil, defaults: defaults,
                                installation: .init(codexInstalled: true, claudeInstalled: true, additional: [.antigravity]))
        addTeardownBlock {
            await model.shutdown()
            removeTestDefaults(domain)
        }
        var layout = CompactIslandLayout.load(from: defaults)
        let page = VStack(alignment: .leading, spacing: 22) {
            PageHeader(title: SettingsPane.notifications.title)
            SettingsNotificationsPane(model: model, notificationPreference: SystemNotificationPreference(defaults: defaults),
                                      layout: Binding(get: { layout }, set: { layout = $0 }),
                                      lowBalance: .constant(nil), spikeLimit: .constant(nil), providers: [.codex, .claude, .antigravity],
                                      openDeepSeek: {}, openTaskList: {})
        }
        .padding(.horizontal, 32).padding(.top, 22)
        .frame(width: 704, height: 760, alignment: .topLeading)
        .background(MainPalette.page)
        .pacerAccent(.blue)
        .environment(\.colorScheme, .dark)

        let frame = NSRect(x: -20_000, y: -20_000, width: 704, height: 760)
        let window = NSWindow(contentRect: frame, styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = NSHostingView(rootView: page)
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(300))
        let root = try XCTUnwrap(window.contentView)
        root.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: bitmap)
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
            .write(to: directory.appendingPathComponent("notifications-" + L10n.language.rawValue + ".png"))
        window.close()
    }
}
