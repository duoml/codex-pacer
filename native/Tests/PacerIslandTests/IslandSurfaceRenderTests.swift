import AppKit
import SwiftUI
import XCTest
@testable import PacerCore
@testable import PacerIsland
import PacerTestSupport

@MainActor
final class IslandSurfaceRenderTests: XCTestCase {
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    /// The background opacity fades the solid faces toward what is behind
    /// them: the face itself at 100%, a good way toward white at 60%, further
    /// at the 30% floor, and never past it. Liquid Glass needs a real window's
    /// backdrop, so it is not drawn here.
    func testBackgroundOpacityFadesTheSolidFacesTowardWhatIsBehindThem() async throws {
        for appearance in [IslandAppearance.classic, .graphite] {
            let opaque = try await renderSurface(appearance: appearance, opacity: 1)
            let sixty = try await renderSurface(appearance: appearance, opacity: 0.6)
            let thirty = try await renderSurface(appearance: appearance, opacity: 0.3)
            for channel in 0..<3 {
                XCTAssertLessThan(opaque[channel], 0.15, "\(appearance.rawValue): fully opaque is the dark face")
                XCTAssertGreaterThan(sixty[channel] - opaque[channel], 0.25, "\(appearance.rawValue) at 60%")
                XCTAssertGreaterThan(thirty[channel] - sixty[channel], 0.15, "\(appearance.rawValue) at 30% is lighter than at 60%")
                XCTAssertLessThan(thirty[channel], 0.95, "\(appearance.rawValue) at 30% still tints what is behind")
            }
            // The lowest value the setting stores is the floor, never fully clear.
            let floored = try await renderSurface(appearance: appearance, opacity: IslandBackgroundOpacity.clamped(0))
            XCTAssertEqual(floored, thirty)
        }
    }

    /// Every bar size draws its content inside its own height. With
    /// `PACER_UI_QA_OUTPUT` set, the collapsed bar is drawn in each size.
    func testCollapsedBarKeepsItsContentInsideEverySize() async throws {
        let domain = testDefaultsName("island-surface-render-tests")
        let defaults = try XCTUnwrap(UserDefaults(suiteName: domain))
        let model = IslandModel(demo: true, demoClock: { self.now }, demoArguments: ["--demo-antigravity"], defaults: defaults)
        addTeardownBlock { await model.shutdown(); removeTestDefaults(domain) }
        let data = try JSONSerialization.data(withJSONObject: ["rateLimits": [
            "primary": ["usedPercent": 20, "windowDurationMins": 300, "resetsAt": self.now.addingTimeInterval(9000).timeIntervalSince1970],
            "secondary": ["usedPercent": 70, "windowDurationMins": 10080, "resetsAt": self.now.addingTimeInterval(151200).timeIntervalSince1970]]])
        model.quota = try QuotaSnapshot.decode(data, capturedAt: now)
        let output = ProcessInfo.processInfo.environment["PACER_UI_QA_OUTPUT"].map { URL(fileURLWithPath: $0, isDirectory: true) }
        if let output { try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true) }

        for size in CompactBarSize.allCases {
            size.save(to: defaults)
            let height = CGFloat(size.metrics.height)
            model.baseHeaderHeight = height; model.topHeight = height; model.notchWidth = 0
            model.applySettings(sourceChanged: false)
            let bar = CompactIslandHeader(model: model, baseHeight: height, notchWidth: 0)
                .frame(width: 420)
                .background(Color.black)
                .environment(\.colorScheme, .dark)
            let (bitmap, scale) = try await render(bar, width: 420, height: height)
            if let output {
                try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
                    .write(to: output.appendingPathComponent("bar-size-\(size.rawValue).png"))
            }
            let rows = Int((height * scale).rounded())
            // Along the bar's middle, the top and bottom rows stay background: no glyph is cut by the edge.
            for y in [0, rows - 1] {
                var brightest: Double = 0
                for x in stride(from: Int(60 * scale), to: Int(360 * scale), by: 2) {
                    brightest = max(brightest, try brightness(bitmap, x: x, y: y))
                }
                XCTAssertLessThan(brightest, 0.2, "\(size.rawValue): content reaches the bar's \(y == 0 ? "bottom" : "top") edge")
            }
        }
    }

    // MARK: Helpers

    private func renderSurface(appearance: IslandAppearance, opacity: Double) async throws -> [Double] {
        let island = Color.clear.frame(width: 200, height: 60)
            .modifier(IslandSurface(appearance: appearance, attached: false, flatEdge: nil, expanded: false, progress: 0, opacity: opacity))
            .background(Color.white)
        let (bitmap, scale) = try await render(island, width: 200, height: 60)
        let color = try XCTUnwrap(bitmap.colorAt(x: Int(100 * scale), y: Int(30 * scale)))
        let srgb = try XCTUnwrap(color.usingColorSpace(.sRGB))
        return [srgb.redComponent, srgb.greenComponent, srgb.blueComponent].map { Double($0) }
    }

    private func render<Content: View>(_ content: Content, width: CGFloat, height: CGFloat) async throws -> (NSBitmapImageRep, CGFloat) {
        let host = NSHostingView(rootView: content)
        let window = NSWindow(contentRect: NSRect(x: -20_000, y: -20_000, width: width, height: height), styleMask: .borderless,
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .darkAqua)
        window.contentView = host
        window.orderBack(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(250))
        host.layoutSubtreeIfNeeded()
        let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
        host.cacheDisplay(in: host.bounds, to: bitmap)
        return (bitmap, CGFloat(bitmap.pixelsWide) / width)
    }

    /// The strongest channel of a pixel, from 0 (black) to 1 (white).
    private func brightness(_ bitmap: NSBitmapImageRep, x: Int, y: Int) throws -> Double {
        let color = try XCTUnwrap(try XCTUnwrap(bitmap.colorAt(x: x, y: y)).usingColorSpace(.sRGB))
        return max(color.redComponent, color.greenComponent, color.blueComponent)
    }
}
