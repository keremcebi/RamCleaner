import XCTest
import CMemory
@testable import RamCleanerCore

final class MemoryTests: XCTestCase {
    func testMemoryAccountingIncludesUnaccountedPhysicalPages() {
        // Of 100 physical pages, 80 belong to the usual used categories. The other
        // 20 contain 4 truly free pages, 10 cached pages, and 6 reserved pages.
        var value = rc_memory()
        value.total = 100 * 16_384
        rc_set_memory_usage(&value, 16_384, 7, 3, 8, 2)
        XCTAssertEqual(value.cached, 10 * 16_384)
        XCTAssertEqual(value.used, 86 * 16_384)
    }

    func testMemoryAccountingDoesNotSubtractSpeculativePagesTwice() {
        var value = rc_memory()
        value.total = 100 * 4_096
        rc_set_memory_usage(&value, 4_096, 10, 10, 25, 0)
        XCTAssertEqual(value.cached, 25 * 4_096)
        XCTAssertEqual(value.used, 75 * 4_096)
    }

    func testMemoryAccountingClampsInconsistentCounters() {
        var value = rc_memory()
        value.total = 100 * 16_384
        rc_set_memory_usage(&value, 16_384, 2, 3, 10, 0)
        XCTAssertEqual(value.used, 90 * 16_384)
        rc_set_memory_usage(&value, 16_384, 200, 0, 10, 0)
        XCTAssertEqual(value.used, 0)
        rc_set_memory_usage(&value, 16_384, 0, 0, UInt64.max, UInt64.max)
        XCTAssertEqual(value.cached, value.total)
        XCTAssertEqual(value.used, 0)
    }

    func testMemoryFormattingPreservesActivityMonitorPrecision() {
        XCTAssertEqual(MemoryFormatting.bytes(8 * 1_073_741_824), "8.00 GB")
        XCTAssertEqual(MemoryFormatting.bytes(2_587_717_796), "2.41 GB")
        XCTAssertEqual(MemoryFormatting.bytes(949_800_141), "905.8 MB")
    }

    func testSystemAccountingPreservesMeasuredCountersAndReconcilesPhysicalRemainder() throws {
        let accounting = try XCTUnwrap(SystemMemoryAccounting(used: 4810, anonymous: 2200, wired: 1600, compressed: 370))
        XCTAssertEqual(accounting.otherPhysical, 640)
        XCTAssertEqual(accounting.counterExcess, 0)
        XCTAssertEqual(accounting.anonymous + accounting.wired + accounting.compressed + accounting.otherPhysical, 4810)
        let inconsistent = try XCTUnwrap(SystemMemoryAccounting(used: 100, anonymous: 80, wired: 40, compressed: 10))
        XCTAssertEqual(inconsistent.anonymous, 80)
        XCTAssertEqual(inconsistent.wired, 40)
        XCTAssertEqual(inconsistent.compressed, 10)
        XCTAssertEqual(inconsistent.otherPhysical, 0)
        XCTAssertEqual(inconsistent.counterExcess, 30)
        XCTAssertTrue(inconsistent.differenceText.hasPrefix("−"))
        XCTAssertNil(SystemMemoryAccounting(used: 100, anonymous: UInt64.max, wired: 1, compressed: 0))
        let withBoot = try XCTUnwrap(SystemMemoryAccounting(used: 4810, anonymous: 2200, wired: 1600, compressed: 370, bootReserved: 620))
        XCTAssertEqual(withBoot.bootReserved, 620)
        XCTAssertEqual(withBoot.otherPhysical, 20)
        XCTAssertNil(SystemMemoryAccounting(used: 100, anonymous: UInt64.max, wired: 0, compressed: 0, bootReserved: 1))
    }

    func testOldArchivedMemoryAndProcessesDecodeWithoutInventingMeasurements() throws {
        let memory = try JSONDecoder().decode(MemorySnapshot.self, from: Data(#"{"date":0,"total":100,"used":80,"compressed":10,"wired":20,"cached":15,"pressure":"normal"}"#.utf8))
        XCTAssertNil(memory.anonymous)
        XCTAssertNil(memory.free)
        XCTAssertNil(memory.bootReserved)
        XCTAssertNil(memory.accounting)
        let process = ProcessSample(pid: 10, parentPID: 1, residentBytes: 10, name: "worker", path: "/tools/worker")
        let archived = try JSONEncoder().encode(process)
        let decoded = try JSONDecoder().decode(ProcessSample.self, from: archived)
        XCTAssertNil(decoded.ownerUID)
        XCTAssertTrue(decoded.isOwnedByCurrentUser)
    }

    func testLiveSystemInventoryReportsCoverageAndKeepsActionInventoryOwned() throws {
        let reading = try XCTUnwrap(ProcessSample.readMemoryProcesses())
        XCTAssertEqual(reading.samples.count + reading.unreadableCount, reading.listedCount)
        XCTAssertTrue(reading.samples.contains { $0.pid == ProcessInfo.processInfo.processIdentifier })
        XCTAssertTrue(reading.samples.allSatisfy { $0.ownerUID != nil })
        XCTAssertTrue(reading.userSamples.allSatisfy(\.isOwnedByCurrentUser))
        XCTAssertTrue(reading.systemSamples.allSatisfy { !$0.isOwnedByCurrentUser && $0.listeningPorts.isEmpty && $0.workingDirectory == nil })
        XCTAssertTrue(try XCTUnwrap(ProcessSample.readAll()).allSatisfy(\.isOwnedByCurrentUser))
        let memory = try XCTUnwrap(MemorySnapshot.read())
        let accounting = try XCTUnwrap(memory.accounting)
        XCTAssertEqual(accounting.anonymous + accounting.wired + accounting.compressed + (accounting.bootReserved ?? 0) + accounting.otherPhysical - accounting.counterExcess, memory.used)
        XCTAssertNotNil(memory.free)
    }

    private func app(_ pid: Int32, _ path: String, _ name: String = "App") -> AppIdentity {
        AppIdentity(pid: pid, name: name, bundlePath: path, bundleIdentifier: nil)
    }
    private func process(_ pid: Int32, parent: Int32 = 1, bytes: UInt64 = 100, path: String = "") -> ProcessSample {
        ProcessSample(pid: pid, parentPID: parent, residentBytes: bytes, name: "Process", path: path)
    }

    func testKernelPressureUsesLevelsRatherThanMemoryPercentage() {
        XCTAssertEqual(MemoryPressure(kernelValue: 1), .normal)
        XCTAssertEqual(MemoryPressure(kernelValue: 2), .warning)
        XCTAssertEqual(MemoryPressure(kernelValue: 4), .critical)
        XCTAssertEqual(MemoryPressure(kernelValue: 3), .unknown)
        XCTAssertEqual(MemoryPressure(kernelValue: 0), .unknown)
    }

    func testReparentedChromeHelperBelongsToChrome() {
        let groups = AppGrouping.group(apps: [app(10, "/Applications/Chrome.app")], processes: [
            process(10, bytes: 200),
            process(11, bytes: 800, path: "/Applications/Chrome.app/Contents/Helpers/Renderer"),
            process(12, bytes: 900, path: "/Applications/Chrome.app.backup/Contents/Helper"),
        ])
        XCTAssertEqual(groups.first?.residentBytes, 1000)
        XCTAssertEqual(groups.first?.processCount, 2)
        XCTAssertEqual(groups.first?.processIDs, [10, 11])
        XCTAssertEqual(groups.first?.mainProcess?.pid, 10)
    }

    func testExtensionSubprocessesFollowAncestryAndCyclesTerminate() {
        let groups = AppGrouping.group(apps: [app(10, "/Applications/Code.app")], processes: [
            process(10), process(11, parent: 10), process(12, parent: 11),
            process(20, parent: 21), process(21, parent: 20),
        ])
        XCTAssertEqual(groups.first?.residentBytes, 300)
        XCTAssertEqual(groups.first?.processCount, 3)
    }

    func testNestedRunningAppIsNotCountedTwice() {
        let groups = AppGrouping.group(apps: [app(10, "/Apps/Host.app"), app(20, "/Apps/Host.app/Child.app")], processes: [
            process(10, bytes: 100), process(20, parent: 10, bytes: 200),
            process(21, bytes: 400, path: "/Apps/Host.app/Child.app/Contents/Helper"),
        ])
        XCTAssertEqual(groups.first?.id, 20)
        XCTAssertEqual(groups.first?.residentBytes, 600)
        XCTAssertEqual(groups.reduce(0) { $0 + $1.residentBytes }, 700)
    }

    func testSharedWebKitIsNotAssumedToBelongToSafari() {
        let processes = [process(10), process(11, path: "/System/Library/Frameworks/WebKit.framework/WebContent"),
                         process(12, parent: 10, path: "/System/Library/Frameworks/WebKit.framework/WebContent")]
        let groups = AppGrouping.group(apps: [app(10, "/Apps/Safari.app")], processes: processes)
        XCTAssertEqual(groups.first?.residentBytes, 200)
        XCTAssertEqual(AppGrouping.unattributedWebKit(processes: processes, groups: groups).map(\.pid), [11])
    }

    func testLiveReadingsHavePlausibleBoundsAndIncludeThisProcess() throws {
        let memory = try XCTUnwrap(MemorySnapshot.read())
        XCTAssertGreaterThan(memory.total, 0)
        XCTAssertLessThanOrEqual(memory.used, memory.total)
        XCTAssertGreaterThanOrEqual(memory.fractionUsed, 0)
        XCTAssertLessThanOrEqual(memory.fractionUsed, 1)
        let processes = try XCTUnwrap(ProcessSample.readAll())
        XCTAssertTrue(processes.contains { $0.pid == ProcessInfo.processInfo.processIdentifier })
        XCTAssertTrue(processes.allSatisfy { $0.pid > 0 })
    }
}
