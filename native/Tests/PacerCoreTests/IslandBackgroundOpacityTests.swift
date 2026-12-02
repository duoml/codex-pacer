import XCTest
@testable import PacerCore

final class IslandBackgroundOpacityTests: XCTestCase {
    /// A preferences suite of this test's own, emptied when the test ends.
    private func makeDefaults() -> UserDefaults {
        let name = "island-background-opacity-tests-" + UUID().uuidString
        addTeardownBlock { UserDefaults.standard.removePersistentDomain(forName: name) }
        return UserDefaults(suiteName: name)!
    }

    func testNothingSavedMeansFullyOpaqueAndFullyOpaqueIsStoredAsNothing() {
        let defaults = makeDefaults()
        XCTAssertEqual(IslandBackgroundOpacity.stored(in: defaults), 1)
        IslandBackgroundOpacity.save(1, to: defaults)
        XCTAssertNil(defaults.object(forKey: IslandBackgroundOpacity.defaultsKey), "The default leaves no preference behind")
        IslandBackgroundOpacity.save(0.55, to: defaults)
        XCTAssertEqual(defaults.double(forKey: IslandBackgroundOpacity.defaultsKey), 0.55)
        XCTAssertEqual(IslandBackgroundOpacity.stored(in: defaults), 0.55)
    }

    func testValuesOutsideTheRangeAndPreferenceThatIsNotANumberFallBack() {
        XCTAssertEqual(IslandBackgroundOpacity.clamped(0.1), IslandBackgroundOpacity.minimum)
        XCTAssertEqual(IslandBackgroundOpacity.clamped(4), 1)
        XCTAssertEqual(IslandBackgroundOpacity.clamped(.nan), 1)
        XCTAssertEqual(IslandBackgroundOpacity.clamped(-.infinity), 1)
        let defaults = makeDefaults()
        defaults.set(0.05, forKey: IslandBackgroundOpacity.defaultsKey)
        XCTAssertEqual(IslandBackgroundOpacity.stored(in: defaults), IslandBackgroundOpacity.minimum)
        defaults.set("see-through", forKey: IslandBackgroundOpacity.defaultsKey)
        XCTAssertEqual(IslandBackgroundOpacity.stored(in: defaults), 1)
        defaults.set(true, forKey: IslandBackgroundOpacity.defaultsKey)
        XCTAssertEqual(IslandBackgroundOpacity.stored(in: defaults), 1)
    }

    func testTheLabelRoundsToWholePercent() {
        XCTAssertEqual(IslandBackgroundOpacity.label(1), "100%")
        XCTAssertEqual(IslandBackgroundOpacity.label(0.3), "30%")
        XCTAssertEqual(IslandBackgroundOpacity.label(0.55), "55%")
        XCTAssertEqual(IslandBackgroundOpacity.label(0), "30%")
    }
}
