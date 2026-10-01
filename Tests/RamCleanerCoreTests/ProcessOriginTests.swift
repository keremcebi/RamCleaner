import XCTest
import Foundation
@testable import RamCleanerCore

final class ProcessOriginTests: XCTestCase {
    private func process(_ pid: Int32, parent: Int32 = 1, path: String = "/tools/java",
                         arguments: [String] = [], start: UInt64 = 1_790_844_850,
                         cwd: String? = nil) -> ProcessLaunchDetails {
        .init(sample: .init(pid: pid, parentPID: parent, residentBytes: 600 * 1_048_576,
                           name: URL(fileURLWithPath: path).lastPathComponent, path: path, startSeconds: start),
              arguments: arguments, workingDirectory: cwd)
    }
    private func report(_ process: ProcessLaunchDetails, parents: [ProcessLaunchDetails] = [],
                        gradle: GradleInspection? = nil) -> ProcessInspection {
        .init(inspectedAt: Date(), process: process, ancestors: parents, gradle: gradle, notes: [])
    }
    private func gradle(first: String, latest: String) -> GradleInspection {
        .init(logPath: "/test/daemon.log",
              firstBuild: .init(projectDirectory: first, date: Date(timeIntervalSince1970: 1_790_844_854), line: "first"),
              latestBuild: .init(projectDirectory: latest, date: Date(timeIntervalSince1970: 1_790_845_450), line: "latest"),
              latestFinish: nil, finishLine: nil, configuration: nil, daemonIdleSince: nil)
    }

    func testGradleOriginUsesInitialProjectRatherThanLaterReuse() {
        let details = process(10, arguments: ["java", "org.gradle.launcher.daemon.bootstrap.GradleDaemon", "8.14"])
        let summary = ProcessOriginSummary.make(from: report(details, gradle: gradle(first: "/test/First/android", latest: "/test/Second/android")))
        XCTAssertEqual(summary.message, "Started by an Android build in First.")
        let unavailable = ProcessOriginSummary.make(from: report(details))
        XCTAssertEqual(unavailable.message, "Started for Gradle builds; project unknown.")
    }

    func testKotlinDoesNotGuessAProjectWhenGradleHasServedSeveralProjects() {
        let parent = process(10, arguments: ["org.gradle.launcher.daemon.bootstrap.GradleDaemon"])
        let kotlin = process(11, parent: 10, arguments: ["org.jetbrains.kotlin.daemon.KotlinCompileDaemon"])
        let reused = report(kotlin, parents: [parent], gradle: gradle(first: "/test/First/android", latest: "/test/Second/android"))
        XCTAssertEqual(ProcessOriginSummary.make(from: reused).message, "Started by Gradle to compile Kotlin.")
        let same = report(kotlin, parents: [parent], gradle: gradle(first: "/test/First/android", latest: "/test/First/android"))
        XCTAssertEqual(ProcessOriginSummary.make(from: same).message, "Started by Gradle to compile Kotlin in First.")
    }

    func testRendererAnswersWithApplicationRatherThanHelperExecutable() {
        let editor = process(10, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron")
        let renderer = process(11, parent: 10, path: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Renderer).app/Contents/MacOS/Code Helper (Renderer)", arguments: ["--type=renderer"])
        XCTAssertEqual(ProcessOriginSummary.make(from: report(renderer, parents: [editor])).message,
                       "Started by VS Code to render its interface.")
    }

    func testVSCodeEmulatorShowsItsWorkingProjectAndFullPathEvidence() {
        let editor = process(10, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Code", cwd: "/")
        let codex = process(11, parent: 10, path: "/tools/codex", cwd: "/")
        let emulator = process(12, parent: 11, path: "/sdk/qemu-system-aarch64", cwd: "/Users/test/Development/Fotograf-Netlestirme")
        let summary = ProcessOriginSummary.make(from: report(emulator, parents: [codex, editor]))
        XCTAssertEqual(summary.message, "Started by VS Code. Folder: Fotograf-Netlestirme.")
        XCTAssertTrue(summary.evidence.contains("Process (PID 12) current working folder: /Users/test/Development/Fotograf-Netlestirme."))
        XCTAssertTrue(summary.evidence.contains("not a verified VS Code workspace or the folder at launch"))
    }

    func testVSCodeFolderUsesNearestNonApplicationAncestorWhenChildDirectoryIsGeneric() {
        let editor = process(10, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Code", cwd: "/test/Unrelated")
        let shell = process(11, parent: 10, path: "/bin/zsh", cwd: "/test/Project/android")
        let worker = process(12, parent: 11, path: "/tools/node", cwd: "/")
        let summary = ProcessOriginSummary.make(from: report(worker, parents: [shell, editor]))
        XCTAssertEqual(summary.message, "Started by VS Code. Folder: Project.")
        XCTAssertTrue(summary.evidence.contains("Ancestor zsh (PID 11) current working folder: /test/Project/android."))
        let ownFolder = process(12, parent: 11, path: "/tools/node", cwd: "/test/OwnProject")
        XCTAssertEqual(ProcessOriginSummary.make(from: report(ownFolder, parents: [shell, editor])).message,
                       "Started by VS Code. Folder: OwnProject.")
    }

    func testSharedEditorWorkingDirectoryIsNotAttributedToChildren() {
        let editor = process(10, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Code", cwd: "/test/OtherWindow")
        let helper = process(11, parent: 10, path: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)", cwd: "/test/OtherWindow")
        let worker = process(12, parent: 11, path: "/tools/node")
        for details in [report(worker, parents: [helper, editor]), report(helper, parents: [editor])] {
            let summary = ProcessOriginSummary.make(from: details)
            XCTAssertEqual(summary.message, "Started by VS Code.")
            XCTAssertTrue(summary.evidence.contains("No specific project folder"))
            XCTAssertFalse(summary.evidence.contains("OtherWindow"))
        }
    }

    func testVSCodeFolderRejectsHomeRootsCachesAndUnavailableDirectories() {
        let editor = process(10, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Code", cwd: "/test/OtherWindow")
        let folders: [String?] = [nil, "", "relative/project", "/", "/Users/test", "/Users/test/Library/Android/sdk",
                                  "/Users/test/.gradle/daemon/8.14", "/test/Project/node_modules/tool", "/usr/local/lib"]
        for cwd in folders {
            let worker = process(11, parent: 10, path: "/tools/node", cwd: cwd)
            XCTAssertEqual(ProcessOriginSummary.make(from: report(worker, parents: [editor])).message,
                           "Started by VS Code.", "Unexpected folder attribution for \(cwd ?? "nil")")
        }
    }

    func testSharedWebKitAndOrphanAppsDoNotInventALauncher() {
        let webkit = process(10, path: "/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent")
        XCTAssertEqual(ProcessOriginSummary.make(from: report(webkit)).message,
                       "Web content worker; requesting app unknown.")
        let editor = process(11, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron")
        XCTAssertEqual(ProcessOriginSummary.make(from: report(editor)).message, "VS Code process; original launcher unknown.")
    }

    func testBatchInspectsOffPageProcessesAndCacheRejectsReusedIdentities() async throws {
        let children = (0..<12).map { _ -> Process in
            let child = Process()
            child.executableURL = URL(fileURLWithPath: "/bin/sleep")
            child.arguments = ["30"]
            return child
        }
        defer {
            for child in children where child.isRunning { child.terminate(); child.waitUntilExit() }
        }
        for child in children { try child.run() }
        let pids = Set(children.map(\.processIdentifier))
        var samples: [ProcessSample] = []
        for _ in 0..<100 {
            samples = ProcessSample.readAll() ?? []
            if samples.filter({ pids.contains($0.pid) && $0.path == "/bin/sleep" }).count == 12 { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let entries = samples.filter { pids.contains($0.pid) && $0.path == "/bin/sleep" }.map {
            ProcessEntry(sample: $0, category: .other, title: "sleep", context: "", canStop: false)
        }
        XCTAssertEqual(entries.count, 12)
        let inspector = ProcessOriginInspector()
        let result = await inspector.summaries(entries: entries, samples: samples, now: 10)
        XCTAssertEqual(result.count, 12)
        XCTAssertNotEqual(result[ProcessIdentity(try XCTUnwrap(entries.last).sample)], .unavailable)
        let original = try XCTUnwrap(entries.first).sample
        let reused = ProcessSample(pid: original.pid, parentPID: original.parentPID, residentBytes: 0,
                                   name: original.name, path: original.path, startSeconds: original.startSeconds + 1)
        let replacement = ProcessEntry(sample: reused, category: .other, title: "sleep", context: "", canStop: false)
        let changed = await inspector.summaries(entries: [replacement], samples: samples, now: 11)
        XCTAssertEqual(changed.count, 1)
        XCTAssertEqual(changed[ProcessIdentity(reused)], .unavailable)
        XCTAssertNil(changed[ProcessIdentity(original)])
        let empty = await inspector.summaries(entries: [], samples: samples, now: 12)
        XCTAssertTrue(empty.isEmpty)
    }
}
