import XCTest
import Darwin
@testable import RamCleanerCore

final class AssistantTests: XCTestCase {
    private func sample(_ pid: Int32 = 10, parent: Int32 = 1, start: UInt64 = 100,
                        cpu: UInt64? = 1_000_000, read: UInt64? = 0, written: UInt64? = 0,
                        mib: UInt64 = 300) -> ProcessSample {
        ProcessSample(pid: pid, parentPID: parent, residentBytes: mib * 1_048_576,
            name: "test", path: "/Applications/Google Chrome.app/Contents/Helpers/chrome_crashpad_handler", startSeconds: start,
            footprintBytes: mib * 1_048_576, cpuNanoseconds: cpu,
            diskReadBytes: read, diskWrittenBytes: written)
    }
    private func opportunity(_ sample: ProcessSample = ProcessSample(pid: 10, parentPID: 1,
            residentBytes: 300 * 1_048_576, name: "test", path: "/Applications/Google Chrome.app/Contents/Helpers/chrome_crashpad_handler", startSeconds: 100,
            footprintBytes: 300 * 1_048_576, cpuNanoseconds: 1_000_000, diskReadBytes: 0, diskWrittenBytes: 0),
            idle: Double = 600, protected: Set<Int32> = [], reliable: Bool = true) -> OptimizationOpportunity {
        AssistantRanking.rank(entries: ProcessInventory.entries(processes: [sample]), activity: [sample.pid:
            ProcessActivity(idleSeconds: idle, cpuPercent: 0, reliable: reliable, reason: "test")],
            protectedPIDs: protected, thresholds: AssistantThresholds()).first!
    }

    func testBriefCpuAndTinyDiskWorkPreserveIdle() {
        var tracker = ActivityTracker()
        let initial = tracker.update(samples: [sample()], foregroundPIDs: [], now: 0)[10]!
        XCTAssertFalse(initial.reliable)
        XCTAssertEqual(initial.idleSeconds, 0)
        let idle = tracker.update(samples: [sample()], foregroundPIDs: [], now: 10)[10]!
        XCTAssertEqual(idle.idleSeconds, 10)
        XCTAssertEqual(idle.cpuPercent, 0)
        XCTAssertTrue(idle.reliable)
        let cpu = tracker.update(samples: [sample(cpu: 201_000_000)], foregroundPIDs: [], now: 20)[10]!
        XCTAssertEqual(cpu.cpuPercent!, 2, accuracy: 0.001)
        XCTAssertEqual(cpu.idleSeconds, 20)
        let disk = tracker.update(samples: [sample(cpu: 201_000_000, read: 1)], foregroundPIDs: [], now: 30)[10]!
        XCTAssertEqual(disk.idleSeconds, 30)
        XCTAssertEqual(disk.reason, "Minor background activity tolerated")
        let foreground = tracker.update(samples: [sample(cpu: 201_000_000, read: 1)], foregroundPIDs: [10], now: 40)[10]!
        XCTAssertEqual(foreground.idleSeconds, 0)
        XCTAssertEqual(foreground.reason, "App in use")
    }

    func testReadBurstsResetIdleUnlessReadsAreIgnored() {
        var counting = ActivityTracker()
        var writesOnly = ActivityTracker(countsDiskReads: false)
        for tracker in [0, 1] {
            func update(_ s: ProcessSample, _ now: Double) -> ProcessActivity {
                tracker == 0 ? counting.update(samples: [s], foregroundPIDs: [], now: now)[10]!
                    : writesOnly.update(samples: [s], foregroundPIDs: [], now: now)[10]!
            }
            _ = update(sample(), 0)
            _ = update(sample(), 10)
            _ = update(sample(), 20)
            // A 1 MiB page-in burst in 3 seconds, like an idle Claude worker under memory pressure.
            let read = update(sample(read: 1_048_576), 23)
            XCTAssertEqual(read.idleSeconds, tracker == 0 ? 0 : 23)
            let write = update(sample(read: 1_048_576, written: 1_048_576), 26)
            XCTAssertEqual(write.idleSeconds, 0)
            XCTAssertEqual(write.reason, "Disk activity at or above 64 KiB/s")
        }
    }

    func testSleepGapsMissingCountersAndReusedPidNeverInheritIdle() {
        var tracker = ActivityTracker()
        _ = tracker.update(samples: [sample()], foregroundPIDs: [], now: 0)
        _ = tracker.update(samples: [sample()], foregroundPIDs: [], now: 10)
        let resumed = tracker.update(samples: [sample()], foregroundPIDs: [], now: 600)[10]!
        XCTAssertEqual(resumed.idleSeconds, 0)
        XCTAssertFalse(resumed.reliable)
        let reused = tracker.update(samples: [sample(start: 101)], foregroundPIDs: [], now: 610)[10]!
        XCTAssertFalse(reused.reliable)
        let missing = tracker.update(samples: [sample(start: 101, cpu: nil)], foregroundPIDs: [], now: 620)[10]!
        XCTAssertFalse(missing.reliable)
        _ = tracker.update(samples: [], foregroundPIDs: [], now: 630)
        XCTAssertFalse(tracker.update(samples: [sample()], foregroundPIDs: [], now: 640)[10]!.reliable)
    }

    func testSmallGrowthAndChildExitAreTolerated() {
        var tracker = ActivityTracker()
        _ = tracker.update(samples: [sample(), sample(11, parent: 10)], foregroundPIDs: [], now: 0)
        _ = tracker.update(samples: [sample(), sample(11, parent: 10)], foregroundPIDs: [], now: 10)
        let exited = tracker.update(samples: [sample()], foregroundPIDs: [], now: 20)[10]!
        XCTAssertEqual(exited.idleSeconds, 20)
        let growth = tracker.update(samples: [sample(mib: 302)], foregroundPIDs: [], now: 30)[10]!
        XCTAssertEqual(growth.idleSeconds, 30)
        let largeGrowth = tracker.update(samples: [sample(mib: 313)], foregroundPIDs: [], now: 40)[10]!
        XCTAssertEqual(largeGrowth.idleSeconds, 0)
        XCTAssertEqual(largeGrowth.reason, "Significant memory growth")
        let regression = tracker.update(samples: [sample(cpu: 1, mib: 313)], foregroundPIDs: [], now: 50)[10]!
        XCTAssertFalse(regression.reliable)
        XCTAssertEqual(regression.idleSeconds, 0)
    }

    func testCpuMustBeSustainedAcrossSamplesAtEitherScanInterval() {
        for interval in [3.0, 10.0] {
            var tracker = ActivityTracker()
            _ = tracker.update(samples: [sample(cpu: 0)], foregroundPIDs: [], now: 0)
            for tick in 1...4 {
                let now = Double(tick) * interval
                let activity = tracker.update(samples: [sample(cpu: UInt64(now * 20_000_000))],
                                              foregroundPIDs: [], now: now)[10]!
                let sustained = tick >= 2 && now >= 10
                XCTAssertEqual(activity.idleSeconds, sustained ? 0 : now)
            }
        }
    }

    func testCpuSpikeDoesNotCarryAcrossAQuietSample() {
        var tracker = ActivityTracker()
        _ = tracker.update(samples: [sample(cpu: 0)], foregroundPIDs: [], now: 0)
        _ = tracker.update(samples: [sample(cpu: 200_000_000)], foregroundPIDs: [], now: 10)
        _ = tracker.update(samples: [sample(cpu: 200_000_000)], foregroundPIDs: [], now: 20)
        let secondSpike = tracker.update(samples: [sample(cpu: 400_000_000)], foregroundPIDs: [], now: 30)[10]!
        XCTAssertEqual(secondSpike.idleSeconds, 30)
        let sustained = tracker.update(samples: [sample(cpu: 600_000_000)], foregroundPIDs: [], now: 40)[10]!
        XCTAssertEqual(sustained.idleSeconds, 0)
    }

    func testDiskToleranceUsesCombinedRateAtEitherScanInterval() {
        for interval in [3.0, 10.0] {
            var tracker = ActivityTracker()
            _ = tracker.update(samples: [sample()], foregroundPIDs: [], now: 0)
            let small = UInt64(interval * 1_024)
            let background = tracker.update(samples: [sample(read: small, written: small)],
                                            foregroundPIDs: [], now: interval)[10]!
            XCTAssertEqual(background.idleSeconds, interval)
            let halfThreshold = UInt64(interval * 32_768)
            let busy = tracker.update(samples: [sample(read: small + halfThreshold, written: small + halfThreshold)],
                                      foregroundPIDs: [], now: interval * 2)[10]!
            XCTAssertEqual(busy.idleSeconds, 0)
            XCTAssertEqual(busy.reason, "Disk activity at or above 64 KiB/s")
        }
    }

    func testMinorChildWorkPreservesIdleForAncestors() {
        var tracker = ActivityTracker()
        let family = [sample(), sample(11, parent: 10), sample(12, parent: 11)]
        _ = tracker.update(samples: family, foregroundPIDs: [], now: 0)
        _ = tracker.update(samples: family, foregroundPIDs: [], now: 10)
        let background = [sample(), sample(11, parent: 10), sample(12, parent: 11, written: 1)]
        let activity = tracker.update(samples: background, foregroundPIDs: [], now: 20)
        for pid: Int32 in [10, 11, 12] {
            XCTAssertEqual(activity[pid]!.idleSeconds, 20)
        }
        let unknownChild = family + [sample(13, parent: 12, cpu: nil)]
        let unknown = tracker.update(samples: unknownChild, foregroundPIDs: [], now: 30)
        for pid: Int32 in [10, 11, 12, 13] {
            XCTAssertFalse(unknown[pid]!.reliable)
            XCTAssertEqual(unknown[pid]!.idleSeconds, 0)
        }
    }

    func testBusyGrandchildProtectsAncestorsAndParentCyclesTerminate() {
        var tracker = ActivityTracker()
        let first = [sample(10, parent: 12), sample(11, parent: 10), sample(12, parent: 11)]
        _ = tracker.update(samples: first, foregroundPIDs: [], now: 0)
        _ = tracker.update(samples: first, foregroundPIDs: [], now: 10)
        let busy = [sample(10, parent: 12), sample(11, parent: 10), sample(12, parent: 11, cpu: 1_000_000_000)]
        _ = tracker.update(samples: busy, foregroundPIDs: [], now: 20)
        let sustained = [sample(10, parent: 12), sample(11, parent: 10), sample(12, parent: 11, cpu: 2_000_000_000)]
        let activity = tracker.update(samples: sustained, foregroundPIDs: [], now: 30)
        XCTAssertEqual(activity[10]!.idleSeconds, 0)
        XCTAssertEqual(activity[11]!.idleSeconds, 0)
        XCTAssertEqual(activity[12]!.idleSeconds, 0)
    }

    func testProcessListRequiresAllConfiguredCleanupThresholds() {
        XCTAssertFalse(opportunity(sample(mib: 300), idle: 59).meetsDisplayThresholds)
        XCTAssertFalse(opportunity(sample(mib: 49), idle: 60).meetsDisplayThresholds)
        XCTAssertFalse(opportunity(sample(mib: 50), idle: 60).meetsDisplayThresholds)
        let visible = opportunity(sample(mib: 100), idle: 300)
        XCTAssertTrue(visible.meetsDisplayThresholds)
        XCTAssertTrue(visible.eligible)
        XCTAssertFalse(opportunity(sample(mib: 99), idle: 600).meetsDisplayThresholds)
        XCTAssertFalse(opportunity(sample(mib: 500), idle: 299).meetsDisplayThresholds)
        XCTAssertFalse(opportunity(sample(mib: 100), idle: 600, protected: [10]).meetsDisplayThresholds)
        XCTAssertFalse(opportunity(reliable: false).meetsDisplayThresholds)
        XCTAssertFalse(opportunity(sample(cpu: nil)).meetsDisplayThresholds)
    }

    func testScoreIsMibTimesMinutesAndAllThresholdsMustPass() {
        let large = sample(10, mib: 500)
        let smaller = sample(11, mib: 300)
        let ranked = AssistantRanking.rank(entries: ProcessInventory.entries(processes: [large, smaller]),
            activity: [10: ProcessActivity(idleSeconds: 240, cpuPercent: 0, reliable: true, reason: "test"),
                       11: ProcessActivity(idleSeconds: 600, cpuPercent: 0, reliable: true, reason: "test")],
            protectedPIDs: [], thresholds: AssistantThresholds())
        XCTAssertEqual(ranked.map(\.id), [11, 10])
        XCTAssertEqual(ranked[0].score, 3000)
        XCTAssertTrue(ranked[0].eligible)
        XCTAssertFalse(ranked[1].eligible) // High score alone is insufficient: only four minutes idle.
        XCTAssertFalse(opportunity(sample(mib: 99), idle: 3600).eligible)
        XCTAssertTrue(opportunity(sample(mib: 100), idle: 300).eligible)
        XCTAssertEqual(opportunity(sample(mib: 100), idle: 300).score, 500)
        XCTAssertFalse(opportunity(sample(mib: 100), idle: 299).eligible)
        XCTAssertFalse(opportunity(protected: [10]).eligible)
        XCTAssertFalse(opportunity(reliable: false).eligible)
        let clamped = AssistantThresholds(idleMinutes: .nan, memoryMiB: -1, score: .infinity)
        XCTAssertEqual(clamped.idleMinutes, 5)
        XCTAssertEqual(clamped.memoryMiB, 16)
        XCTAssertEqual(clamped.score, 500)
    }

    func testCurrentCpuBurstHidesCandidateEvenBeforeIdleTimerResets() {
        var tracker = ActivityTracker()
        let quiet = sample()
        for tick in 0...60 {
            _ = tracker.update(samples: [quiet], foregroundPIDs: [], now: Double(tick) * 10)
        }
        let busy = sample(cpu: 201_000_000)
        let observed = tracker.update(samples: [busy], foregroundPIDs: [], now: 610)
        XCTAssertEqual(observed[10]?.idleSeconds, 610)
        let ranked = AssistantRanking.rank(entries: ProcessInventory.entries(processes: [busy]), activity: observed,
                                          protectedPIDs: [], thresholds: AssistantThresholds())
        XCTAssertFalse(ranked[0].meetsDisplayThresholds)
        XCTAssertFalse(ranked[0].eligible)
        XCTAssertTrue(ranked[0].reason.contains("CPU activity"))
    }

    func testAutomationRequiresExactGrantPressureAndEnabledState() {
        var planner = AutomationPlanner()
        let candidate = opportunity()
        let grants = [candidate.identity: false]
        XCTAssertNil(planner.next(opportunities: [candidate], grants: [:], pressure: .critical, enabled: true, now: 0))
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .normal, enabled: true, now: 0))
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .unknown, enabled: true, now: 0))
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: false, now: 0))
        let request = planner.next(opportunities: [candidate], grants: grants, pressure: .warning, enabled: true, now: 0)!
        XCTAssertFalse(request.force)
        planner.record(request, now: 0)
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: true, now: 120))
        let restarted = opportunity(sample(start: 101))
        XCTAssertNil(planner.next(opportunities: [restarted], grants: grants, pressure: .critical, enabled: true, now: 130))
    }

    func testAutomaticStopAndForceUseTheDisplayedIdleDespiteMinorBackgroundWork() {
        var tracker = ActivityTracker()
        var current = sample()
        _ = tracker.update(samples: [current], foregroundPIDs: [], now: 0)
        var activity: [Int32: ProcessActivity] = [:]
        // Routine writes throughout the idle window must not postpone automatic eligibility.
        for tick in 1...60 {
            current = sample(written: UInt64(tick))
            activity = tracker.update(samples: [current], foregroundPIDs: [], now: Double(tick) * 10)
        }
        func rank(_ activity: [Int32: ProcessActivity]) -> OptimizationOpportunity {
            AssistantRanking.rank(entries: ProcessInventory.entries(processes: [current]), activity: activity,
                                  protectedPIDs: [], thresholds: AssistantThresholds()).first!
        }
        let candidate = rank(activity)
        XCTAssertEqual(candidate.activity.idleSeconds, 600)
        XCTAssertTrue(candidate.eligible)
        let grants = [candidate.identity: true]
        var stopPlanner = AutomationPlanner()
        var forcePlanner = AutomationPlanner()
        let request = forcePlanner.next(opportunities: [candidate], grants: grants, pressure: .critical,
                                        enabled: true, now: 600)!
        forcePlanner.record(request, now: 600)
        current = sample(cpu: 101_000_000, read: 128, written: 61, mib: 302)
        activity = tracker.update(samples: [current], foregroundPIDs: [], now: 620)
        let background = rank(activity)
        XCTAssertEqual(background.activity.idleSeconds, 620)
        XCTAssertTrue(background.eligible)
        let stop = stopPlanner.next(opportunities: [background], grants: grants, pressure: .critical,
                                    enabled: true, now: 620)
        XCTAssertEqual(stop?.opportunity.activity.idleSeconds, background.activity.idleSeconds)
        XCTAssertEqual(stop?.force, false)
        let force = forcePlanner.next(opportunities: [background], grants: grants, pressure: .critical,
                                      enabled: true, now: 620)
        XCTAssertEqual(force?.opportunity.activity.idleSeconds, background.activity.idleSeconds)
        XCTAssertEqual(force?.force, true)
        // Significant resumed work resets the shared timer and cancels a pending escalation.
        current = sample(cpu: 101_000_000, read: 128, written: 10_485_760, mib: 302)
        activity = tracker.update(samples: [current], foregroundPIDs: [], now: 630)
        let busy = rank(activity)
        XCTAssertEqual(busy.activity.idleSeconds, 0)
        XCTAssertFalse(busy.eligible)
        XCTAssertNil(forcePlanner.next(opportunities: [busy], grants: grants, pressure: .critical,
                                       enabled: true, now: 630))
        XCTAssertNil(forcePlanner.next(opportunities: [candidate], grants: grants, pressure: .critical,
                                       enabled: true, now: 640))
    }

    func testForceNeedsSeparatePermissionGraceAndFreshEligibility() {
        var planner = AutomationPlanner()
        let candidate = opportunity()
        let grants = [candidate.identity: true]
        let stop = planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: true, now: 0)!
        planner.record(stop, now: 0)
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: true, now: 19))
        XCTAssertNil(planner.next(opportunities: [opportunity(idle: 0)], grants: grants, pressure: .critical, enabled: true, now: 20))
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .normal, enabled: true, now: 20))
        XCTAssertNil(planner.next(opportunities: [candidate], grants: [candidate.identity: false], pressure: .critical, enabled: true, now: 20))
        // The earlier busy sample canceled escalation permanently for that attempt.
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: true, now: 20))
        planner.reset()
        planner.record(planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: true, now: 0)!, now: 0)
        let force = planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: true, now: 20)!
        XCTAssertTrue(force.force)
        planner.record(force, now: 20)
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: true, now: 120))
    }

    func testAutomaticStopsAreRateLimitedAndExitedAttemptsArePruned() {
        var planner = AutomationPlanner()
        let first = opportunity(sample(10))
        let second = opportunity(sample(11))
        let grants = [first.identity: false, second.identity: false]
        planner.record(planner.next(opportunities: [first, second], grants: grants, pressure: .warning, enabled: true, now: 0)!, now: 0)
        XCTAssertNil(planner.next(opportunities: [first, second], grants: grants, pressure: .warning, enabled: true, now: 59))
        XCTAssertEqual(planner.next(opportunities: [second], grants: grants, pressure: .warning, enabled: true, now: 60)?.opportunity.id, 11)
    }

    func testRecommendationRequiresPressureAndRespectsCooldownSnoozeAndGrants() {
        var planner = RecommendationPlanner()
        let first = opportunity(sample(10))
        let second = opportunity(sample(11))
        func next(_ now: Double, pressure: MemoryPressure = .warning, grants: [ProcessIdentity: Bool] = [:],
                  visible: Bool = false, enabled: Bool = true, popups: Bool = true) -> OptimizationOpportunity? {
            planner.next(opportunities: [first, second], grants: grants, pressure: pressure,
                         enabled: enabled, popups: popups, automatic: true, panelVisible: visible, now: now)
        }
        XCTAssertNil(next(0, pressure: .normal))
        XCTAssertNil(next(0, visible: true))
        XCTAssertNil(next(0, enabled: false))
        XCTAssertNil(next(0, popups: false))
        XCTAssertNil(next(0, grants: [first.identity: false, second.identity: true]))
        XCTAssertEqual(next(0)?.id, 10)
        XCTAssertNil(next(299))
        XCTAssertEqual(next(300)?.id, 11)
        XCTAssertNil(next(600)) // Per-process suppression lasts 30 minutes.
        planner.snooze(now: 1500)
        XCTAssertNil(next(1800))
        XCTAssertEqual(next(2400)?.id, 10)
    }

    func testForceEscalationExpiresAndCannotGainPermissionAfterStop() {
        var planner = AutomationPlanner()
        let candidate = opportunity()
        let grants = [candidate.identity: true]
        let request = planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: true, now: 0)!
        planner.record(request, now: 0)
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: true, now: 61))
        planner.reset()
        let stopOnly = planner.next(opportunities: [candidate], grants: [candidate.identity: false], pressure: .critical, enabled: true, now: 0)!
        planner.record(stopOnly, now: 0)
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: true, now: 20))
        planner.reset()
        planner.record(request, now: 0)
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: false, now: 10))
        XCTAssertNil(planner.next(opportunities: [candidate], grants: grants, pressure: .critical, enabled: true, now: 20))
    }

    /// The kernel reports CPU in Mach ticks (125/3 ns on Apple Silicon); samples must hold real nanoseconds.
    func testSampledCPUMatchesKnownBurn() throws {
        func sampled() throws -> UInt64 {
            let own = ProcessInfo.processInfo.processIdentifier
            return try XCTUnwrap(ProcessSample.readAll()?.first { $0.pid == own }?.cpuNanoseconds)
        }
        func processCPU() -> UInt64 { clock_gettime_nsec_np(CLOCK_PROCESS_CPUTIME_ID) }
        let outerStart = processCPU()
        let before = try sampled()
        let start = processCPU()
        while processCPU() - start < 300_000_000 {}
        let burned = Double(processCPU() - start)
        let after = try sampled()
        let outer = Double(processCPU() - outerStart)
        // The samples lie between the two clock pairs, so their difference must too (5% for clock lag).
        let measured = Double(after - before)
        XCTAssertGreaterThanOrEqual(measured, burned * 0.95)
        XCTAssertLessThanOrEqual(measured, outer * 1.05)
    }

    /// 100 ms of work after the sample must block the signal, so both readings must share one unit.
    func testNativeIdleGuardRejectsBriefCPUWorkSinceSample() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-u", "-c", """
            import sys, time
            print('ready')
            sys.stdin.readline()
            end = time.process_time() + 0.1
            while time.process_time() < end: pass
            print('done')
            time.sleep(60)
            """]
        let input = Pipe(), output = Pipe()
        child.standardInput = input
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        func sampled() throws -> ProcessSample {
            try XCTUnwrap(ProcessSample.readAll()?.first { $0.pid == child.processIdentifier })
        }
        XCTAssertFalse(output.fileHandleForReading.availableData.isEmpty)
        let before = try sampled()
        input.fileHandleForWriting.write(Data("go\n".utf8))
        XCTAssertFalse(output.fileHandleForReading.availableData.isEmpty)
        let after = try sampled()
        let used = Double(try XCTUnwrap(after.cpuNanoseconds)) - Double(try XCTUnwrap(before.cpuNanoseconds))
        XCTAssertGreaterThanOrEqual(used, 95_000_000)
        XCTAssertLessThan(used, 200_000_000)
        // Only the CPU reading is old, so nothing else can cause the rejection.
        let stale = ProcessSample(pid: after.pid, parentPID: after.parentPID,
            residentBytes: after.residentBytes, name: after.name, path: after.path,
            startSeconds: after.startSeconds, startMicroseconds: after.startMicroseconds,
            footprintBytes: after.footprintBytes, cpuNanoseconds: before.cpuNanoseconds,
            diskReadBytes: after.diskReadBytes, diskWrittenBytes: after.diskWrittenBytes)
        XCTAssertEqual(stale.requestIdleStop(force: true), EBUSY)
        XCTAssertTrue(child.isRunning)
        XCTAssertEqual(after.requestIdleStop(), 0)
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, SIGTERM)
    }

    func testNativeIdleGuardRejectsChangedCountersThenStopsOnlyFixture() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        child.arguments = ["-u", "-c", "import time; print('ready',flush=True); time.sleep(60)"]
        let output = Pipe()
        child.standardOutput = output
        child.standardError = FileHandle.nullDevice
        try child.run()
        defer { if child.isRunning { child.terminate(); child.waitUntilExit() } }
        XCTAssertFalse(output.fileHandleForReading.availableData.isEmpty)
        let live = try XCTUnwrap(ProcessSample.readAll()?.first { $0.pid == child.processIdentifier })
        XCTAssertNotNil(live.cpuNanoseconds)
        XCTAssertNotNil(live.diskReadBytes)
        let invalid = ProcessSample(pid: live.pid, parentPID: live.parentPID,
            residentBytes: live.residentBytes, name: live.name, path: live.path,
            startSeconds: live.startSeconds, startMicroseconds: live.startMicroseconds,
            footprintBytes: live.footprintBytes, cpuNanoseconds: .max,
            diskReadBytes: live.diskReadBytes, diskWrittenBytes: live.diskWrittenBytes)
        XCTAssertEqual(invalid.requestIdleStop(force: true), EBUSY)
        XCTAssertTrue(child.isRunning)
        XCTAssertEqual(live.requestIdleStop(), 0)
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, SIGTERM)
    }
}
