import XCTest
@testable import RamCleanerCore

final class AdvisorSchedulerTests: XCTestCase {
    func testFirstOpenAnalyzesUnlessDisabled() {
        let s = AdvisorScheduler()
        XCTAssertTrue(s.shouldAnalyzeOnOpen(enabled: true, now: 0))
        XCTAssertFalse(s.shouldAnalyzeOnOpen(enabled: false, now: 0))
    }

    func testReusesAnalysisForFiveMinutes() {
        var s = AdvisorScheduler()
        s.started()
        XCTAssertFalse(s.shouldAnalyzeOnOpen(enabled: true, now: 1), "already running")
        s.succeeded(now: 10)
        XCTAssertFalse(s.shouldAnalyzeOnOpen(enabled: true, now: 10 + 299))
        XCTAssertTrue(s.shouldAnalyzeOnOpen(enabled: true, now: 10 + 300))
    }

    func testFailureRetriesOnNextOpenUnlessRateLimited() {
        var s = AdvisorScheduler()
        s.started(); s.failed(now: 0)
        XCTAssertTrue(s.shouldAnalyzeOnOpen(enabled: true, now: 1))
        s.started(); s.failed(now: 1, retryAfter: 120)
        XCTAssertFalse(s.shouldAnalyzeOnOpen(enabled: true, now: 60))
        XCTAssertTrue(s.shouldAnalyzeOnOpen(enabled: true, now: 121))
    }

    func testResetForgetsLastAnalysis() {
        var s = AdvisorScheduler()
        s.started(); s.succeeded(now: 0)
        s.reset()
        XCTAssertTrue(s.shouldAnalyzeOnOpen(enabled: true, now: 1))
    }
}
