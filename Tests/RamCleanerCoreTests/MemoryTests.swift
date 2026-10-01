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
