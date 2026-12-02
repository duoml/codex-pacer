import AppKit
import SwiftUI
import XCTest
import PacerCore
@testable import PacerIsland
import PacerTestSupport

/// Opt-in, like the other QA renders: with `PACER_UI_QA_OUTPUT` set, draws
/// whole Settings pages to PNGs, with this Mac's real installations found.
@MainActor
final class SettingsPagesRenderTests: XCTestCase {
    func testRenderSettingsPagesForQA() async throws {
        guard let path = ProcessInfo.processInfo.environment["PACER_UI_QA_OUTPUT"] else { throw XCTSkip("opt-in render") }
        let domain = testDefaultsName("settings-pages-render")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        defaults.set(true, forKey: "systemNotifications")
        // A relay address without a key: the Claude page shows the relay row beside the key field.
        defaults.set("https://relay.example", forKey: IslandModel.claudeRelayBaseURLKey)
        let model = IslandModel(demo: false, demoArguments: nil, defaults: defaults)
        addTeardownBlock {
            await model.shutdown()
            removeTestDefaults(domain)
        }
        let preference = SystemNotificationPreference(defaults: defaults)
        let previousPane = UserDefaults.standard.string(forKey: SettingsPane.defaultsKey)
        addTeardownBlock { UserDefaults.standard.removeObject(forKey: SettingsPane.defaultsKey) }
        defer { if let previousPane { UserDefaults.standard.set(previousPane, forKey: SettingsPane.defaultsKey) } }
        let directory = URL(fileURLWithPath: path, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        for pane in ["appearance", "overview", "claude", "modules", "harness.zcode", "harness.opencode"] {
            UserDefaults.standard.set(pane, forKey: SettingsPane.defaultsKey)
            let page = SettingsView(model: model, updater: AppUpdater(enabled: false, defaults: defaults), notificationPreference: preference,
                                    launchAtLogin: LaunchAtLoginPreference(demo: false), onClose: {})
                .environment(\.colorScheme, .dark)
            // Tall enough to reach the rows below the material tiles on the Appearance page.
            let frame = NSRect(x: -20_000, y: -20_000, width: 980, height: 940)
            let window = NSWindow(contentRect: frame, styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: .darkAqua)
            window.contentView = NSHostingView(rootView: page)
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(500))
            let root = try XCTUnwrap(window.contentView)
            root.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
            root.cacheDisplay(in: root.bounds, to: bitmap)
            try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                .write(to: directory.appendingPathComponent("settings-" + pane.replacingOccurrences(of: ".", with: "-") + ".png"))
            window.close()
        }
    }
}
