import Foundation

/// Decides when the Claude advisor runs. Side-effect free, like RecommendationPlanner.
/// Time is monotonic uptime (seconds), matching the other planners.
///
/// Rule: analyze each time the menu bar panel opens, unless an analysis finished in the last 5 minutes.
/// Nothing runs while the panel is closed.
public struct AdvisorScheduler: Sendable {
    /// A successful analysis newer than this is reused instead of running a new one.
    public var freshness: TimeInterval
    public private(set) var inFlight = false
    public private(set) var lastAnalysis: TimeInterval?
    private var retryAfterUntil: TimeInterval = 0

    public init(freshness: TimeInterval = 5 * 60) { self.freshness = freshness }

    /// Call when the popover opens. True means start an analysis now.
    public func shouldAnalyzeOnOpen(enabled: Bool, now: TimeInterval) -> Bool {
        guard enabled, !inFlight, now >= retryAfterUntil else { return false }
        guard let last = lastAnalysis else { return true }
        return now - last >= freshness
    }

    public mutating func started() { inFlight = true }

    public mutating func succeeded(now: TimeInterval) {
        inFlight = false
        lastAnalysis = now
    }

    /// A failure doesn't count as an analysis, so the next open retries,
    /// except when the API asked us to wait (429 retry-after).
    public mutating func failed(now: TimeInterval, retryAfter: TimeInterval? = nil) {
        inFlight = false
        if let retryAfter { retryAfterUntil = now + retryAfter }
    }

    /// Settings changed (key, model, opt-in): the next open analyzes again.
    public mutating func reset() {
        inFlight = false; lastAnalysis = nil; retryAfterUntil = 0
    }
}
