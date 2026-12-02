import AppKit
import SwiftUI
import XCTest
@testable import PacerCore
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class QuotaDialRowTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// Three services side by side, one of them on a relay allowance: every dial gets the same
    /// width, and the allowance keeps its used / limit / left lines for the lone-service layout.
    /// With `PACER_UI_QA_OUTPUT` set, both layouts are also drawn to PNG.
    func testARelayAllowanceTakesOneDialWidthAmongOtherServices() async throws {
        let domain = testDefaultsName("quota-dial-row-tests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let clock = now
        let model = IslandModel(demo: true, demoClock: { clock }, demoArguments: ["--demo-antigravity"], defaults: defaults)
        addTeardownBlock {
            await model.shutdown()
            removeTestDefaults(domain)
        }
        model.selectProvider(.claude)
        model.quota = QuotaSnapshot(buckets: [.allowance(.init(used: 2029.86, limit: 4000), id: "claude")],
                                    capturedAt: now, accountScope: "synthetic-relay", resetCredits: nil)
        let output = ProcessInfo.processInfo.environment["PACER_UI_QA_OUTPUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }

        let snapshots = [AgentProvider.codex: model.providerQuota(.codex), .claude: model.providerQuota(.claude),
                         .antigravity: model.providerQuota(.antigravity)].compactMapValues { $0 }
        let together = QuotaDashboardPresentation.layout(providers: [.codex, .claude, .antigravity], snapshots: snapshots, style: .split, now: now)
        XCTAssertEqual(together.kind, QuotaDashboardPresentation.Kind.splitRings)
        XCTAssertEqual(together.slots.map(\.provider), [.codex, .claude, .antigravity], "The allowance is one dial among the others")
        XCTAssertEqual(together.slots.map(\.period), [QuotaDashboardPresentation.Period.weekly, nil, .weekly])
        let alone = QuotaDashboardPresentation.layout(providers: [.claude], snapshots: snapshots, style: .split, now: now)
        XCTAssertEqual(alone.kind, .splitSingle, "Alone, it has the room for its lines")

        for style in [ExpandedQuotaStyle.split, .classic] {
            style.save(to: defaults)
            model.applySettings(sourceChanged: false)
            for (providers, name) in [([AgentProvider.codex, .claude, .antigravity], "row"), ([.claude], "alone")] {
                let page = QuotaDashboardView(model: model, providers: providers)
                    .padding(16).frame(width: 420, alignment: .topLeading).background(Color.black)
                    .environment(\.colorScheme, .dark)
                let host = NSHostingView(rootView: page)
                let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: 420, height: 300), styleMask: .borderless, backing: .buffered, defer: false)
                window.isReleasedWhenClosed = false
                window.appearance = NSAppearance(named: .darkAqua)
                window.contentView = host
                window.orderBack(nil)
                try await Task.sleep(for: .milliseconds(250))
                let root = try XCTUnwrap(window.contentView)
                root.layoutSubtreeIfNeeded()
                if let output {
                    let bitmap = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
                    root.cacheDisplay(in: root.bounds, to: bitmap)
                    try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                        .write(to: output.appendingPathComponent("quota-\(style.rawValue)-\(name).png"))
                }
                window.close()
            }
        }
    }

}
