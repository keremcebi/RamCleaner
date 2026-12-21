import XCTest
import Darwin
@testable import RamCleanerCore

final class SimulatorDeviceTests: XCTestCase {
    private let launchdPath = "/Library/Developer/CoreSimulator/Volumes/iOS_23F77/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 26.5.simruntime/Contents/Resources/RuntimeRoot/sbin/launchd_sim"

    private func sample(_ pid: Int32, parent: Int32 = 1, resident: UInt64 = 10,
                        footprint: UInt64? = nil, path: String? = nil) -> ProcessSample {
        ProcessSample(pid: pid, parentPID: parent, residentBytes: resident, name: "launchd_sim",
                      path: path ?? launchdPath, startSeconds: 100, footprintBytes: footprint)
    }

    private func withDevice(_ body: (URL, String, [String: Any], ProcessLaunchDetails) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("simulator tests \(UUID().uuidString)")
        let id = UUID().uuidString
        let device = directory.appendingPathComponent(id)
        try FileManager.default.createDirectory(at: device, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let metadata: [String: Any] = ["UDID": id, "name": "iPhone 17 Pro", "state": 3,
                                      "runtime": "com.apple.CoreSimulator.SimRuntime.iOS-26-5"]
        try write(metadata, to: device)
        let details = ProcessLaunchDetails(sample: sample(900_001), arguments: [launchdPath,
            device.appendingPathComponent("data/var/run/launchd_bootstrap.plist").path], workingDirectory: nil)
        try body(device, id, metadata, details)
    }

    private func write(_ metadata: [String: Any], to device: URL) throws {
        try PropertyListSerialization.data(fromPropertyList: metadata, format: .binary, options: 0)
            .write(to: device.appendingPathComponent("device.plist"))
    }

    func testBootedDeviceUsesMatchingMetadataAndExactShutdownTarget() throws {
        try withDevice { directory, id, _, details in
            let device = try XCTUnwrap(SimulatorDevice.identify(details: details))
            XCTAssertEqual(device.name, "iPhone 17 Pro")
            XCTAssertEqual(device.runtime, "iOS 26.5")
            XCTAssertEqual(device.id, id)
            XCTAssertEqual(device.shutdownArguments, ["simctl", "--set", directory.deletingLastPathComponent().path, "shutdown", id])
            XCTAssertFalse(device.shutdownArguments.contains("all"))
            XCTAssertFalse(device.entry.canStop)
            XCTAssertNil(device.entry.cleanupSafetyReason)
            // An absent/reused native identity must reject before launching any tool.
            XCTAssertEqual(device.requestShutdown(), EBUSY)
        }
    }

    func testCryptexMountedRuntimeIsRecognized() throws {
        let cryptexPath = "/private/var/run/com.apple.security.cryptexd/mnt/com.apple.iPhoneOS.SimulatorRuntime-v24.3.64.0.zyIPae/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS 27.3.simruntime/Contents/Resources/RuntimeRoot/sbin/launchd_sim"
        try withDevice { _, id, _, details in
            let cryptex = ProcessLaunchDetails(sample: sample(900_001, path: cryptexPath),
                arguments: [cryptexPath] + details.arguments.dropFirst(), workingDirectory: nil)
            XCTAssertEqual(SimulatorDevice.identify(details: cryptex)?.id, id)
            let elsewhere = "/tmp/fake/iOS.simruntime/Contents/Resources/RuntimeRoot/sbin/launchd_sim"
            let spoofed = ProcessLaunchDetails(sample: sample(900_001, path: elsewhere),
                arguments: [elsewhere] + details.arguments.dropFirst(), workingDirectory: nil)
            XCTAssertNil(SimulatorDevice.identify(details: spoofed))
        }
    }

    func testStoppedDeletedMismatchedAndNonIOSDevicesAreRejected() throws {
        try withDevice { directory, _, metadata, details in
            for (key, value) in [("state", 1 as Any), ("isDeleted", true as Any),
                                 ("UDID", UUID().uuidString as Any),
                                 ("runtime", "com.apple.CoreSimulator.SimRuntime.tvOS-26-0" as Any),
                                 ("name", "" as Any)] {
                var invalid = metadata
                invalid[key] = value
                try write(invalid, to: directory)
                XCTAssertNil(SimulatorDevice.identify(details: details), key)
            }
            try FileManager.default.removeItem(at: directory.appendingPathComponent("device.plist"))
            XCTAssertNil(SimulatorDevice.identify(details: details))
        }
    }

    func testAmbiguousLaunchArgumentsAndUnrelatedExecutablesAreRejected() throws {
        try withDevice { _, _, _, details in
            let ambiguous = ProcessLaunchDetails(sample: details.sample,
                arguments: details.arguments + [details.arguments[1]], workingDirectory: nil)
            XCTAssertNil(SimulatorDevice.identify(details: ambiguous))
            let unrelated = ProcessLaunchDetails(sample: sample(900_001, path: "/tmp/launchd_sim"),
                arguments: details.arguments, workingDirectory: nil)
            XCTAssertNil(SimulatorDevice.identify(details: unrelated))
            let otherUser = ProcessSample(pid: 900_001, parentPID: 1, residentBytes: 0,
                name: "launchd_sim", path: launchdPath, startSeconds: 100, ownerUID: getuid() + 1)
            XCTAssertNil(SimulatorDevice.identify(details: ProcessLaunchDetails(sample: otherUser,
                arguments: details.arguments, workingDirectory: nil)))
        }
    }

    func testEachDeviceAggregatesOnlyItsOwnRuntimeDescendants() {
        let first = SimulatorDevice(id: UUID().uuidString, name: "First", runtime: "iOS 26.5",
            deviceSetPath: "/tmp/devices", root: sample(10, resident: 20), memoryBytes: 0, processCount: 0)
        let second = SimulatorDevice(id: UUID().uuidString, name: "Second", runtime: "iOS 26.5",
            deviceSetPath: "/tmp/devices", root: sample(20, resident: 30), memoryBytes: 0, processCount: 0)
        let samples = [first.root, second.root, sample(11, parent: 10, resident: 999, footprint: 100),
                       sample(12, parent: 11, resident: 50), sample(21, parent: 20, resident: 70),
                       sample(30, resident: 1000), sample(40, parent: 41), sample(41, parent: 40)]
        let devices = SimulatorDevice.withMemory(devices: [first, second], samples: samples)
        XCTAssertEqual(devices[0].memoryBytes, 170)
        XCTAssertEqual(devices[0].processCount, 3)
        XCTAssertEqual(devices[1].memoryBytes, 100)
        XCTAssertEqual(devices[1].processCount, 2)
    }
}
