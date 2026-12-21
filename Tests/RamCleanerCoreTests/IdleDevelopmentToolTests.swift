import XCTest
import Darwin
@testable import RamCleanerCore

final class IdleDevelopmentToolTests: XCTestCase {
    private let memory = MemorySnapshot(date: Date(timeIntervalSince1970: 0), total: 16384 * 1_048_576,
        used: 12000 * 1_048_576, compressed: 2048 * 1_048_576, wired: 1024 * 1_048_576,
        cached: 1024 * 1_048_576, swapUsed: 512 * 1_048_576, pressure: .warning)
    private let xcodeLLDB = "/Applications/Xcode.app/Contents/SharedFrameworks/LLDB.framework/Versions/A/Resources/lldb-rpc-server"

    private func entry(path: String? = nil, footprintMiB: UInt64 = 4_700, ports: [UInt16] = [],
                       counters: Bool = true, category: ProcessCategory = .other,
                       canStop: Bool = false) -> ProcessEntry {
        let sample = ProcessSample(pid: 81411, parentPID: 500, residentBytes: 100, name: "lldb-rpc-server",
                                   path: path ?? xcodeLLDB, startSeconds: 1_790_000_000, listeningPorts: ports,
                                   footprintBytes: footprintMiB * 1_048_576,
                                   cpuNanoseconds: counters ? 0 : nil, diskReadBytes: counters ? 0 : nil,
                                   diskWrittenBytes: counters ? 0 : nil)
        // High-memory entries for unrecognized processes are built with canStop: false.
        return ProcessEntry(sample: sample, category: category, title: "lldb-rpc-server", context: "", canStop: canStop)
    }

    private func idle(_ seconds: TimeInterval, cpu: Double? = 0, reliable: Bool = true) -> ProcessActivity {
        ProcessActivity(idleSeconds: seconds, cpuPercent: cpu, reliable: reliable, reason: "test")
    }

    func testRecognizesKnownHelpersByExecutableOnly() {
        XCTAssertEqual(entry().developmentTool?.name, "Xcode debugger")
        for name in ["SourceKitService", "sourcekit-lsp", "clangd", "XCBBuildService"] {
            XCTAssertNotNil(entry(path: "/Applications/Xcode.app/Contents/Developer/usr/bin/\(name)").developmentTool, name)
        }
        XCTAssertNil(entry(path: "/usr/local/bin/node").developmentTool)
        XCTAssertNil(entry(path: "/tmp/lldb-rpc-server-copy").developmentTool)
    }

    func testIdleLargeHelperCanBeStoppedEvenWhenGenericCleanupCannot() {
        let helper = entry()
        XCTAssertNil(helper.cleanupSafetyReason, "Not a generic cleanup candidate")
        XCTAssertTrue(helper.canManuallyStopDevelopmentTool(activity: idle(360)))
    }

    func testRequiresObservedIdleQuietCPUAndReliableReadings() {
        let helper = entry()
        XCTAssertFalse(helper.canManuallyStopDevelopmentTool(activity: nil))
        XCTAssertFalse(helper.canManuallyStopDevelopmentTool(activity: idle(IdleDevelopmentTool.minimumIdleSeconds - 1)))
        XCTAssertTrue(helper.canManuallyStopDevelopmentTool(activity: idle(IdleDevelopmentTool.minimumIdleSeconds)))
        XCTAssertFalse(helper.canManuallyStopDevelopmentTool(activity: idle(600, cpu: 2)))
        XCTAssertFalse(helper.canManuallyStopDevelopmentTool(activity: idle(600, cpu: nil)))
        XCTAssertFalse(helper.canManuallyStopDevelopmentTool(activity: idle(600, reliable: false)))
        XCTAssertFalse(entry(counters: false).canManuallyStopDevelopmentTool(activity: idle(600)),
                       "The native idle check needs CPU and disk counters")
    }

    func testRequiresOver500MBAndANonSystemPath() {
        XCTAssertFalse(entry(footprintMiB: 500).canManuallyStopDevelopmentTool(activity: idle(600)))
        XCTAssertTrue(entry(footprintMiB: 501).canManuallyStopDevelopmentTool(activity: idle(600)))
        XCTAssertFalse(entry(path: "/System/Library/Frameworks/lldb-rpc-server").canManuallyStopDevelopmentTool(activity: idle(600)))
        XCTAssertFalse(entry(path: "/usr/libexec/clangd").canManuallyStopDevelopmentTool(activity: idle(600)))
    }

    func testServersKeepTheirOwnStopAction() {
        let server = entry(path: "/Applications/Xcode.app/Contents/Developer/usr/bin/sourcekit-lsp",
                           ports: [7777], category: .localhost, canStop: true)
        XCTAssertTrue(server.canManuallyStopLocalhost)
        XCTAssertFalse(server.canManuallyStopDevelopmentTool(activity: idle(600)))
    }

    func testStopRequestRefusesWithoutIdleEvidence() {
        // EBUSY is returned before any signal, so this never touches a real process.
        XCTAssertEqual(DevelopmentProcessBridge.requestDevelopmentToolStop(entry(), activity: idle(10)), EBUSY)
        XCTAssertEqual(DevelopmentProcessBridge.requestDevelopmentToolStop(entry(), activity: nil, force: true), EBUSY)
    }

    func testAdvisorOffersStopDevToolOnlyWhenIdle() {
        let helper = entry()
        func allowed(_ activity: ProcessActivity) -> [AdvisorAction] {
            let opportunity = AssistantRanking.rank(entries: [helper], activity: [helper.id: activity],
                                                    protectedPIDs: [], thresholds: .init())[0]
            var builder = AdvisorSnapshotBuilder(now: Date(), home: "/Users/someone")
            builder.addProcess(opportunity)
            return builder.build(memory: memory).0.items[0].allowedActions
        }
        XCTAssertEqual(allowed(idle(600)), [.stopDevTool])
        XCTAssertEqual(allowed(idle(30)), [])
    }
}
