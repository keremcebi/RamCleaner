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
        s.started(now: 1)
        XCTAssertFalse(s.shouldAnalyzeOnOpen(enabled: true, now: 1), "already running")
        s.succeeded(now: 10)
        XCTAssertFalse(s.shouldAnalyzeOnOpen(enabled: true, now: 10 + 299))
        XCTAssertTrue(s.shouldAnalyzeOnOpen(enabled: true, now: 10 + 300))
    }

    func testFailureRetriesOnNextOpenUnlessRateLimited() {
        var s = AdvisorScheduler()
        s.started(now: 0); s.failed(now: 0)
        XCTAssertTrue(s.shouldAnalyzeOnOpen(enabled: true, now: 1))
        s.started(now: 1); s.failed(now: 1, retryAfter: 120)
        XCTAssertFalse(s.shouldAnalyzeOnOpen(enabled: true, now: 60))
        XCTAssertTrue(s.shouldAnalyzeOnOpen(enabled: true, now: 121))
    }

    func testRerunsForNewActionsOnlyAfterSuccessAndGap() {
        var s = AdvisorScheduler()
        XCTAssertFalse(s.shouldReanalyzeForNewActions(enabled: true, now: 1000), "No analysis yet")
        s.started(now: 0); s.succeeded(now: 5)
        XCTAssertFalse(s.shouldReanalyzeForNewActions(enabled: true, now: 59))
        XCTAssertTrue(s.shouldReanalyzeForNewActions(enabled: true, now: 60))
        XCTAssertFalse(s.shouldReanalyzeForNewActions(enabled: false, now: 60))
        s.started(now: 60)
        XCTAssertFalse(s.shouldReanalyzeForNewActions(enabled: true, now: 200), "Already running")
        s.failed(now: 61)
        XCTAssertFalse(s.shouldReanalyzeForNewActions(enabled: true, now: 100), "A failed rerun still waits the gap")
        XCTAssertTrue(s.shouldReanalyzeForNewActions(enabled: true, now: 120))
    }

    func testResetForgetsLastAnalysis() {
        var s = AdvisorScheduler()
        s.started(now: 0); s.succeeded(now: 0)
        s.reset()
        XCTAssertTrue(s.shouldAnalyzeOnOpen(enabled: true, now: 1))
    }
}
