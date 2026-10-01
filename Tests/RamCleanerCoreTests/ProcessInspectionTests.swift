import XCTest
import Foundation
import Darwin
@testable import RamCleanerCore

final class ProcessInspectionTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_790_844_850) // 2026-10-01 08:54:10 UTC
    private let header = "2026-10-01T11:54:13.540+0300 [DEBUG] [DaemonMain] Starting daemon"
    private func build(_ time: String, project: String) -> String {
        "2026-10-01T\(time)+0300 [INFO] [org.gradle.launcher.daemon.server.DefaultIncomingConnectionHandler] Received command: Build{id=abc, currentDir=\(project)}."
    }
    private func finish(_ time: String) -> String {
        "2026-10-01T\(time)+0300 [DEBUG] [org.gradle.launcher.daemon.server.exec.ExecuteBuild] The daemon has finished executing the build."
    }

    func testBuildAttributionSupportsSpacesAndLaterProjectReuse() throws {
        let report = try XCTUnwrap(GradleInspection.parse(
            head: header + "\n" + build("11:54:14.405", project: "/Users/test/First Project/android"),
            tail: build("12:45:07.816", project: "/Users/test/Second/android") + "\n" + finish("12:46:33.536"),
            logPath: "/test/daemon.log", processStart: start))
        XCTAssertEqual(report.firstBuild?.projectDirectory, "/Users/test/First Project/android")
        XCTAssertEqual(report.latestBuild?.projectDirectory, "/Users/test/Second/android")
        XCTAssertNotNil(report.latestFinish)
    }

    func testPreviousFinishDoesNotMarkNewerBuildFinished() throws {
        let report = try XCTUnwrap(GradleInspection.parse(
            head: header + "\n" + build("11:54:14.405", project: "/test/android") + "\n" + finish("12:01:39.730"),
            tail: build("12:45:07.816", project: "/test/android"), logPath: "/test/log", processStart: start))
        XCTAssertNil(report.latestFinish)
        XCTAssertNil(report.finishLine)
    }

    func testReusedPIDLogAndUntimestampedTaskOutputAreRejected() throws {
        XCTAssertNil(GradleInspection.parse(head: header, tail: "", logPath: "/test/log",
                                           processStart: start.addingTimeInterval(300)))
        let report = try XCTUnwrap(GradleInspection.parse(head: header,
            tail: "Received command: Build{id=abc, currentDir=/fake/project}\nBUILD SUCCESSFUL",
            logPath: "/test/log", processStart: start))
        XCTAssertNil(report.latestBuild)
        XCTAssertNil(report.latestFinish)
    }

    func testInspectsLiveProcessWithoutReadingEnvironmentAndRejectsWrongIdentity() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        child.environment = ["RAMCLEANER_TEST_SECRET": "should-never-appear-in-report"]
        child.currentDirectoryURL = FileManager.default.temporaryDirectory
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        // run() can return before exec completes; wait for the requested executable.
        var sample: ProcessSample?
        for _ in 0..<100 {
            sample = ProcessSample.readAll()?.first { $0.pid == child.processIdentifier && $0.path == "/bin/sleep" }
            if sample != nil { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        let live = try XCTUnwrap(sample)
        let report = try ProcessInspection.read(live)
        XCTAssertEqual(report.process.arguments.last, "30")
        XCTAssertNotNil(report.process.workingDirectory)
        XCTAssertFalse(report.displayText.contains("should-never-appear-in-report"))
        XCTAssertFalse(report.process.arguments.contains("RAMCLEANER_TEST_SECRET"))
        let stale = ProcessSample(pid: live.pid, parentPID: live.parentPID, residentBytes: 0,
                                  name: live.name, path: live.path, startSeconds: live.startSeconds + 1)
        XCTAssertThrowsError(try ProcessInspection.read(stale))
        child.terminate()
        child.waitUntilExit()
        XCTAssertThrowsError(try ProcessInspection.read(live))
    }
}
