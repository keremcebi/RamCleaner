import XCTest
import Darwin
@testable import RamCleanerCore

final class EmulatorShutdownTests: XCTestCase {
    private func inspection(ports: [UInt16], truncated: Bool = false) -> ProcessInspection {
        let path = "/Users/test/Custom SDK/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless"
        let sample = ProcessSample(pid: 123, parentPID: 1, residentBytes: 100, name: "qemu", path: path,
                                   startSeconds: 100, listeningPorts: ports, portsTruncated: truncated)
        return ProcessInspection(inspectedAt: Date(), process: .init(sample: sample,
            arguments: [path, "-avd", "TestDevice", "-no-window"], workingDirectory: nil),
            ancestors: [], gradle: nil, notes: [])
    }

    func testShutdownTargetsOnlyTheSelectedPIDsConsoleAndItsSDK() throws {
        let plan = try XCTUnwrap(EmulatorShutdown.make(from: inspection(ports: [5554, 5555, 8554])))
        XCTAssertEqual(plan.serial, "emulator-5554")
        XCTAssertEqual(plan.deviceName, "TestDevice")
        XCTAssertEqual(plan.executable.path, "/Users/test/Custom SDK/platform-tools/adb")
        XCTAssertNil(EmulatorShutdown.make(from: inspection(ports: [])))
        XCTAssertNil(EmulatorShutdown.make(from: inspection(ports: [5554])))
        XCTAssertNil(EmulatorShutdown.make(from: inspection(ports: [5554, 5555, 5556, 5557])))
        XCTAssertNil(EmulatorShutdown.make(from: inspection(ports: [5554, 5555], truncated: true)))
    }

    func testWrongDeviceOrMalformedADBOutputCannotAuthorizeShutdown() {
        XCTAssertTrue(EmulatorShutdown.matchesDevice("TestDevice\r\nOK\r\n", expected: "TestDevice"))
        XCTAssertFalse(EmulatorShutdown.matchesDevice("OtherDevice\nOK\n", expected: "TestDevice"))
        XCTAssertFalse(EmulatorShutdown.matchesDevice("TestDevice\nKO: error\n", expected: "TestDevice"))
        XCTAssertFalse(EmulatorShutdown.matchesDevice("TestDevice\n", expected: "TestDevice"))
        XCTAssertFalse(EmulatorShutdown.matchesDevice("TestDevice\nOK\nOtherDevice", expected: "TestDevice"))
    }

    func testToolUsesLiteralArgumentsAndTimesOutWithoutBlockingTheApp() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let tool = directory.appendingPathComponent("fake adb")
        try Data("#!/bin/sh\nprintf '%s\\n' \"$@\"\n".utf8).write(to: tool)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tool.path)
        let literal = "device name; $(false)"
        let result = BoundedCommand.run(executable: tool, arguments: ["-s", literal, "emu", "kill"])
        XCTAssertEqual(result.status, 0)
        XCTAssertEqual(result.output, "-s\n\(literal)\nemu\nkill\n")
        try Data("#!/bin/sh\nexec /bin/sleep 10\n".utf8).write(to: tool)
        XCTAssertEqual(BoundedCommand.run(executable: tool, arguments: [], timeout: 0.05).status, ETIMEDOUT)
        try Data("#!/bin/sh\nexit 1\n".utf8).write(to: tool)
        XCTAssertEqual(BoundedCommand.run(executable: tool, arguments: []).status, EIO)
    }
}
