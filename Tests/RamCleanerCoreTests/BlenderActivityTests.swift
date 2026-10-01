import XCTest
import Darwin
@testable import RamCleanerCore

final class BlenderActivityTests: XCTestCase {
    private var directory: URL!
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func sample(_ pid: Int32 = 10, parent: Int32 = 1, start: UInt64 = 100,
                        path: String = "/Applications/Blender.app/Contents/MacOS/Blender") -> ProcessSample {
        ProcessSample(pid: pid, parentPID: parent, residentBytes: 300 * 1_048_576, name: "Blender",
                      path: path, startSeconds: start,
                      startMicroseconds: 123, footprintBytes: 300 * 1_048_576,
                      cpuNanoseconds: 0, diskReadBytes: 0, diskWrittenBytes: 0)
    }
    private func write(task: String = "baking", uptime: Double = 600, dirty: Bool = false,
                       overrides: [String: Any] = [:]) throws {
        let process = sample()
        var report: [String: Any] = ["version": 2, "pid": process.pid, "startSeconds": process.startSeconds,
            "startMicroseconds": process.startMicroseconds, "path": process.path,
            "uptime": uptime, "task": task, "unsavedChanges": dirty]
        report.merge(overrides) { _, new in new }
        let url = directory.appendingPathComponent("10.json")
        try JSONSerialization.data(withJSONObject: report).write(to: url, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }
    private func entries(now: Double = 600) -> [ProcessEntry] {
        BlenderActivityBridge.applying(to: ProcessInventory.entries(processes: [sample()]),
                                       directory: directory, now: now)
    }
    private func rank(_ entries: [ProcessEntry]) -> [OptimizationOpportunity] {
        AssistantRanking.rank(entries: entries,
            activity: [10: ProcessActivity(idleSeconds: 600, cpuPercent: 0, reliable: true, reason: "Low CPU")],
            protectedPIDs: [], thresholds: AssistantThresholds())
    }

    func testLiveJobsAndUnsavedChangesBlockCleanupDespiteLowCPU() throws {
        for task in ["baking", "rendering", "previewing", "unknown", "fluidBaking", "clothBaking",
                     "simulationBaking", "geometryNodesBaking"] {
            try write(task: task)
            let candidates = rank(entries())
            XCTAssertFalse(candidates[0].eligible)
            XCTAssertFalse(candidates[0].meetsDisplayThresholds)
            XCTAssertTrue(candidates[0].reason.contains("automatic cleanup blocked"))
            var planner = AutomationPlanner()
            XCTAssertNil(planner.next(opportunities: candidates, grants: [candidates[0].identity: true],
                                      pressure: .critical, enabled: true, now: 600))
        }
        try write(task: "ready", dirty: true)
        XCTAssertFalse(rank(entries())[0].eligible)
        XCTAssertFalse(rank(entries())[0].meetsDisplayThresholds)
        try write(task: "ready")
        XCTAssertTrue(rank(entries())[0].eligible)
    }

    func testMissingStaleFutureAndRecycledReportsCannotAuthorizeCleanup() throws {
        XCTAssertFalse(rank(entries())[0].eligible)
        try write(task: "ready", uptime: 584)
        XCTAssertFalse(rank(entries())[0].eligible)
        try write(task: "ready", uptime: 601)
        XCTAssertFalse(rank(entries())[0].eligible)
        for overrides: [String: Any] in [["pid": 11], ["startSeconds": 99], ["startMicroseconds": 0],
                                        ["version": 1], ["version": 3], ["path": "/other/Blender"], ["task": "invalid"]] {
            try write(task: "ready", overrides: overrides)
            XCTAssertFalse(rank(entries())[0].eligible)
        }
        try write(task: "ready")
        XCTAssertTrue(rank(entries(now: 615))[0].eligible)
        XCTAssertFalse(rank(entries(now: 615.01))[0].eligible)
    }

    func testUntrustedAndMalformedFilesAreRejected() throws {
        let url = directory.appendingPathComponent("10.json")
        try write(task: "ready")
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        XCTAssertFalse(rank(entries())[0].eligible)
        try Data("{broken".utf8).write(to: url)
        XCTAssertFalse(rank(entries())[0].eligible)
        try Data(repeating: 32, count: 16_385).write(to: url)
        XCTAssertFalse(rank(entries())[0].eligible)
        try FileManager.default.removeItem(at: url)
        let target = directory.appendingPathComponent("target.json")
        try Data("{}".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        XCTAssertFalse(rank(entries())[0].eligible)
    }

    func testDescendantsInheritBlenderTaskAndBusyJobCancelsForceEscalation() throws {
        let processes = [sample(), sample(11, parent: 10, path: "/tools/python")]
        try write(task: "baking")
        let family = BlenderActivityBridge.applying(to: ProcessInventory.entries(processes: processes),
                                                   directory: directory, now: 600)
        XCTAssertEqual(family.count, 2)
        XCTAssertTrue(family.allSatisfy { $0.blenderActivity?.task == .baking && $0.taskBlocksCleanup })
        try write(task: "ready")
        let ready = rank(entries())[0]
        let readyFamily = BlenderActivityBridge.applying(to: ProcessInventory.entries(processes: processes),
                                                        directory: directory, now: 600)
        XCTAssertNotNil(readyFamily.first { $0.id == 10 }?.cleanupSafetyReason)
        XCTAssertNil(readyFamily.first { $0.id == 11 }?.cleanupSafetyReason)
        let grants = [ready.identity: true]
        var planner = AutomationPlanner()
        let request = try XCTUnwrap(planner.next(opportunities: [ready], grants: grants,
                                               pressure: .critical, enabled: true, now: 600))
        planner.record(request, now: 600)
        try write(task: "rendering", uptime: 610)
        XCTAssertNil(planner.next(opportunities: rank(entries(now: 610)), grants: grants,
                                  pressure: .critical, enabled: true, now: 610))
        try write(task: "ready", uptime: 620)
        XCTAssertNil(planner.next(opportunities: rank(entries(now: 620)), grants: grants,
                                  pressure: .critical, enabled: true, now: 620))
    }

    func testBusyBlenderIsHiddenWithNoIdleTime() throws {
        try write(task: "rendering")
        let candidates = AssistantRanking.rank(entries: entries(), activity: [:],
                                              protectedPIDs: [], thresholds: AssistantThresholds())
        XCTAssertFalse(candidates[0].meetsDisplayThresholds)
        XCTAssertFalse(candidates[0].eligible)
    }

    func testSignalBoundaryRejectsNewJobAndLostHeartbeatAfterReadySample() throws {
        try write(task: "ready")
        let observed = entries()
        XCTAssertTrue(BlenderActivityBridge.allowsAutomaticCleanup(observed[0], entries: observed,
                                                                  directory: directory, now: 600))
        try write(task: "baking", uptime: 602)
        XCTAssertFalse(BlenderActivityBridge.allowsAutomaticCleanup(observed[0], entries: observed,
                                                                   directory: directory, now: 602))
        try write(task: "ready", uptime: 602)
        XCTAssertFalse(BlenderActivityBridge.allowsAutomaticCleanup(observed[0], entries: observed,
                                                                   directory: directory, now: 620))
    }

    func testDifferentCategoryChildInheritsTaskAndNestedBlenderUsesOwnReport() throws {
        let child = ProcessSample(pid: 11, parentPID: 10, residentBytes: 300 * 1_048_576,
                                  name: "claude", path: "/tools/claude", startSeconds: 100)
        try write(task: "baking")
        let family = BlenderActivityBridge.applying(to: ProcessInventory.entries(processes: [sample(), child]),
                                                   directory: directory, now: 600)
        let worker = try XCTUnwrap(family.first { $0.id == 11 })
        XCTAssertEqual(worker.category, .claude)
        XCTAssertEqual(worker.blenderActivity?.task, .baking)
        XCTAssertTrue(worker.taskBlocksCleanup)
        let nested = BlenderActivityBridge.applying(to: ProcessInventory.entries(processes: [sample(), sample(11, parent: 10)]),
                                                   directory: directory, now: 600)
        // A separately launched Blender instance cannot borrow the parent's readiness.
        XCTAssertEqual(nested.first { $0.id == 11 }?.blenderActivity?.task, .unavailable)
    }
}
