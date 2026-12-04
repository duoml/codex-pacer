import Foundation

/// Notices when quota comes back: a window that moved on to a later round with
/// more left, or an allowance whose remaining went up. The first reading is a
/// silent baseline, each round and each increase is news once, and a changed
/// account or relay starts over. A service stops listing a window once it is
/// used up; its last reading is kept, since that is the round the next one
/// has to be compared with.
public struct QuotaRecoveryPolicy: Sendable {
    /// A new round is news only when the one before it ended below this, in percent.
    /// Raise it to 100 to hear about every round.
    public static let lowBeforeReset: Double = 50
    /// Points a new round must have over the last reading of the one before.
    static let minimumGain: Double = 5
    /// An allowance is news when this share of its limit, or this amount, came back.
    static let allowanceGainShare: Double = 0.01
    static let allowanceGainMinimum: Double = 1

    private struct Reading: Equatable, Sendable {
        let reset: Date?
        let remaining: Double?
        let limit: Double?
    }
    private var scope: String?
    private var last: [String: Reading] = [:]
    /// The rounds and increases already announced, by window or allowance.
    private var notified: [String: Set<String>] = [:]

    public init() {}

    /// Titles name the event only; the caller adds the service. `name` tells
    /// windows of one bucket apart, as Antigravity's model groups need.
    public mutating func notices(_ snapshot: QuotaSnapshot, at now: Date, name: ((QuotaBucket) -> String)? = nil) -> [IslandNotice] {
        guard !snapshot.isStale(at: now) else { return [] }
        // A reading without an identity changes nothing: it cannot name another account.
        if let next = snapshot.accountScope, next != scope { last = [:]; notified = [:]; scope = next }
        else if scope == nil { scope = snapshot.accountScope }
        var notices: [IslandNotice] = []
        for bucket in snapshot.buckets {
            let prefix = name?(bucket)
            let named = prefix.map { $0 + " · " } ?? ""
            for window in bucket.windows {
                guard let remaining = window.remainingPercent, remaining.isFinite else { continue }
                let key = window.id
                // A round older than the last one seen is a late answer, not a new one.
                if let reset = window.resetsAt, let previousReset = last[key]?.reset,
                   reset < previousReset.addingTimeInterval(-60) { continue }
                if let reset = window.resetsAt, let previous = last[key], let previousReset = previous.reset,
                   let before = previous.remaining, reset > previousReset.addingTimeInterval(60),
                   remaining >= before + Self.minimumGain, before < Self.lowBeforeReset {
                    let round = String(Int(reset.timeIntervalSince1970 / 60))
                    if notified[key, default: []].insert(round).inserted {
                        notices.append(IslandNotice(id: "quota-restored:" + key + ":" + round, kind: .quotaRestored,
                            title: L10n.text("notice.quota_reset"),
                            detail: named + L10n.text("notice.quota_reset_window", window.label, Int(remaining.rounded()), Int(before.rounded()))))
                    }
                }
                last[key] = Reading(reset: window.resetsAt, remaining: remaining, limit: nil)
            }
            guard let allowance = bucket.allowance, allowance.remaining.isFinite else { continue }
            let key = "allowance:" + bucket.id
            if let previous = last[key], let before = previous.remaining {
                let gain = allowance.remaining - before
                let raised = allowance.limit > (previous.limit ?? allowance.limit) + 0.005
                let worth = max(Self.allowanceGainMinimum, allowance.limit * Self.allowanceGainShare)
                if raised || gain >= worth {
                    let amount = String(Int(allowance.remaining * 100))
                    if notified[key, default: []].insert(amount).inserted {
                        notices.append(IslandNotice(id: "quota-restored:" + key + ":" + amount, kind: .quotaRestored,
                            title: L10n.text("notice.quota_raised"),
                            detail: L10n.text("notice.quota_raised_allowance", allowance.text(allowance.remaining),
                                              allowance.text(before), allowance.text(allowance.limit))))
                    }
                }
            }
            last[key] = Reading(reset: nil, remaining: allowance.remaining, limit: allowance.limit)
        }
        return notices
    }
}
