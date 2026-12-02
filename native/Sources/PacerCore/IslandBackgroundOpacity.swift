import Foundation

/// How opaque the island's background is: 1 draws the material as designed,
/// less lets the desktop show through. It is the user's choice alone; the
/// system's Reduce Transparency setting no longer turns Liquid Glass solid.
public enum IslandBackgroundOpacity {
    public static let defaultsKey = "islandBackgroundOpacity"
    /// Below this the island's text would sit on the desktop itself.
    public static let minimum = 0.3
    public static let step = 0.05

    public static func clamped(_ value: Double) -> Double {
        value.isFinite ? min(1, max(minimum, value)) : 1
    }

    /// The saved value. Nothing saved, or a value that is not a number in
    /// range, means fully opaque.
    public static func stored(in defaults: UserDefaults = .standard) -> Double {
        guard let number = defaults.object(forKey: defaultsKey) as? NSNumber else { return 1 }
        return clamped(number.doubleValue)
    }

    /// Fully opaque is the default, so it is stored as no preference at all.
    public static func save(_ value: Double, to defaults: UserDefaults = .standard) {
        let value = clamped(value)
        if value >= 1 { defaults.removeObject(forKey: defaultsKey) } else { defaults.set(value, forKey: defaultsKey) }
    }

    /// The percentage the Settings row shows.
    public static func label(_ value: Double) -> String { "\(Int((clamped(value) * 100).rounded()))%" }
}
