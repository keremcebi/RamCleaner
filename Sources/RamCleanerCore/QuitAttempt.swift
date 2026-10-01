import Foundation

/// Tracks one manual quit using monotonic time. Force is requested once, after twenty seconds.
public struct QuitAttempt {
    public enum Action: Equatable { case waiting, forceStop, exited, timedOut }
    public let sample: ProcessSample
    private let requestedAt: TimeInterval
    private var forcedAt: TimeInterval?

    public init(sample: ProcessSample, now: TimeInterval) {
        self.sample = sample
        requestedAt = now
    }

    public mutating func advance(now: TimeInterval, isRunning: Bool) -> Action {
        guard isRunning else { return .exited }
        if let forcedAt {
            // Bound the wait even if the kernel cannot finish terminating the process.
            return now - forcedAt >= 5 ? .timedOut : .waiting
        }
        guard now - requestedAt >= 20 else { return .waiting }
        forcedAt = now
        return .forceStop
    }
}
