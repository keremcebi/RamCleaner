import XCTest
@testable import RamCleanerCore

final class QuitAttemptTests: XCTestCase {
    private let sample = ProcessSample(pid: 42, parentPID: 1, residentBytes: 0,
                                       name: "test", path: "/test", startSeconds: 100)

    func testForceIsRequestedOnlyAfterTwentySecondsAndOnlyOnce() {
        var attempt = QuitAttempt(sample: sample, now: 100)
        XCTAssertEqual(attempt.advance(now: 100, isRunning: true), .waiting)
        XCTAssertEqual(attempt.advance(now: 110, isRunning: true), .waiting)
        XCTAssertEqual(attempt.advance(now: 119.999, isRunning: true), .waiting)
        XCTAssertEqual(attempt.advance(now: 120, isRunning: true), .forceStop)
        XCTAssertEqual(attempt.advance(now: 120, isRunning: true), .waiting)
        XCTAssertEqual(attempt.advance(now: 124.999, isRunning: true), .waiting)
    }

    func testNormalExitNeverEscalatesEvenWhenCheckedAfterDeadline() {
        var attempt = QuitAttempt(sample: sample, now: 100)
        XCTAssertEqual(attempt.advance(now: 121, isRunning: false), .exited)
    }

    func testForceWaitsForConfirmedExitAndHasABoundedFailureWait() {
        var exited = QuitAttempt(sample: sample, now: 100)
        XCTAssertEqual(exited.advance(now: 120, isRunning: true), .forceStop)
        XCTAssertEqual(exited.advance(now: 120.25, isRunning: false), .exited)
        var stuck = QuitAttempt(sample: sample, now: 100)
        XCTAssertEqual(stuck.advance(now: 121, isRunning: true), .forceStop)
        XCTAssertEqual(stuck.advance(now: 125.999, isRunning: true), .waiting)
        XCTAssertEqual(stuck.advance(now: 126, isRunning: true), .timedOut)
    }

    func testConcurrentQuitsHaveIndependentDeadlines() {
        var first = QuitAttempt(sample: sample, now: 100)
        var second = QuitAttempt(sample: sample, now: 105)
        XCTAssertEqual(first.advance(now: 120, isRunning: true), .forceStop)
        XCTAssertEqual(second.advance(now: 120, isRunning: true), .waiting)
        XCTAssertEqual(second.advance(now: 125, isRunning: true), .forceStop)
    }
}
