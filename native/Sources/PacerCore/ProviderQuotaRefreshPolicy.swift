import Foundation

/// Native quota polling: 30 seconds expanded, 120 collapsed, doubling failures
/// with the Mac failure counter capped at four.
public enum ProviderQuotaRefreshPolicy {
    /// How long one quota or balance read waits. Replies normally arrive within a
    /// second; slow networks and proxies can take much longer. A read that runs
    /// out keeps the last reading on screen (see each coordinator).
    public static let replyTimeout: TimeInterval = 30
    /// The base intervals of one quota source. Failures double them from there.
    public struct Cadence: Equatable, Sendable {
        public let expanded: TimeInterval, collapsed: TimeInterval
        public init(expanded: TimeInterval, collapsed: TimeInterval) {
            self.expanded = expanded; self.collapsed = collapsed
        }
        /// Anthropic's and OpenAI's services: quota moves within the hour.
        public static let standard = Cadence(expanded: 30, collapsed: 120)
        /// A relay's allowance moves slowly and its server is less dependable: two minutes
        /// while the panel is open, five while it is closed.
        public static let relay = Cadence(expanded: 120, collapsed: 300)
    }
    public static func interval(expanded: Bool, failures: Int, cadence: Cadence = .standard) -> TimeInterval {
        min(600, (expanded ? cadence.expanded : cadence.collapsed) * pow(2, Double(min(4, max(0, failures)))))
    }
    public static func isDue(lastAttempt: Date?, expanded: Bool, failures: Int, now: Date,
                             force: Bool = false, expansion: Bool = false, cadence: Cadence = .standard) -> Bool {
        let elapsed = lastAttempt.map { now.timeIntervalSince($0) } ?? .infinity
        return force || (expansion && elapsed > 30) || elapsed >= interval(expanded: expanded, failures: failures, cadence: cadence)
    }
}
