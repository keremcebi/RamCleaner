import XCTest
import Darwin
@testable import RamCleanerCore

final class ProcessTests: XCTestCase {
    private func sample(_ pid: Int32, parent: Int32 = 1, path: String, ports: [UInt16] = [],
                        bytes: UInt64 = 100, footprint: UInt64? = nil) -> ProcessSample {
        ProcessSample(pid: pid, parentPID: parent, residentBytes: bytes, name: "test", path: path,
                      startSeconds: 100, listeningPorts: ports, project: "Project", footprintBytes: footprint)
    }

    func testAIToolsAndTheirWorkersRemainSeparateFromVSCode() {
        let entries = ProcessInventory.entries(processes: [
            sample(10, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Code"),
            sample(11, parent: 10, path: "/Users/test/.vscode/extensions/anthropic.claude-code/resources/claude"),
            sample(12, parent: 10, path: "/Users/test/.vscode/extensions/openai.chatgpt/bin/codex"),
            sample(13, parent: 11, path: "/usr/local/bin/python"),
            sample(14, parent: 12, path: "/usr/local/bin/deno"),
        ])
        let categories = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0.category) })
        XCTAssertEqual(categories[10], .vscode)
        XCTAssertEqual(categories[11], .claude)
        XCTAssertEqual(categories[12], .codex)
        XCTAssertEqual(categories[13], .claude)
        XCTAssertEqual(categories[14], .codex)
        XCTAssertEqual(Set(entries.map(\.id)).count, 5)
    }

    func testBrowsersBlenderAndListenersAreNotConfusedWithUnrelatedProcesses() {
        let entries = ProcessInventory.entries(processes: [
            sample(10, path: "/Applications/Google Chrome.app/Contents/Frameworks/Renderer"),
            sample(11, path: "/System/Applications/Safari.app/Contents/MacOS/Safari"),
            sample(12, path: "/Applications/Blender.app/Contents/MacOS/Blender"),
            sample(13, path: "/usr/local/bin/node", ports: [3000, 5173]),
            sample(14, path: "/Users/test/chrome-project/node"),
            sample(15, path: "/Applications/Visual Studio Code.app/Contents/Helpers/chrome_crashpad_handler"),
            sample(16, path: "/System/Library/Frameworks/WebKit.framework/com.apple.WebKit.Networking"),
            sample(17, path: "/System/Library/Frameworks/WebKit.framework/com.apple.WebKit.WebContent"),
        ])
        let byPID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        XCTAssertEqual(byPID[10]?.category, .chrome)
        XCTAssertEqual(byPID[11]?.category, .safari)
        XCTAssertEqual(byPID[12]?.category, .blender)
        XCTAssertEqual(byPID[13]?.category, .localhost)
        XCTAssertTrue(byPID[13]?.detail.contains(":5173") == true)
        XCTAssertNil(byPID[14])
        XCTAssertEqual(byPID[15]?.category, .vscode)
        XCTAssertEqual(byPID[16]?.canStop, false)
        XCTAssertEqual(byPID[17]?.canStop, false)
        XCTAssertEqual(byPID[16]?.matches(category: .safari), true)
        XCTAssertEqual(byPID[13]?.matches(category: .localhost), true)
        XCTAssertEqual(byPID[15]?.matches(category: .localhost), false)
    }

    func testInventoryUsesFootprintUnderCompressionAndParentCyclesTerminate() {
        let entries = ProcessInventory.entries(processes: [
            sample(10, path: "/tools/claude", bytes: 10, footprint: 1000),
            sample(11, path: "/tools/codex", bytes: 200),
            sample(20, parent: 21, path: "/tools/worker"),
            sample(21, parent: 20, path: "/tools/worker"),
        ])
        XCTAssertEqual(entries.map(\.id), [10, 11])
        XCTAssertEqual(entries.first?.memoryBytes, 1000)
    }

    func testHighMemoryVisibilityIncludesUncategorizedAndNonCleanupProcesses() {
        let threshold = ProcessInventory.highMemoryThresholdBytes
        let raw = [
            sample(10, path: "/opt/homebrew/bin/java", bytes: threshold * 3),
            sample(11, path: "/Applications/Visual Studio Code.app/Contents/Helpers/Code Helper (Renderer)",
                   bytes: 10, footprint: threshold * 2),
            sample(12, path: "/tools/worker", bytes: threshold + 1),
            sample(13, path: "/tools/exact-limit", bytes: threshold),
            sample(14, path: "/tools/below-limit", bytes: threshold - 1),
            sample(15, path: "/tools/compressed", bytes: threshold * 4, footprint: threshold),
            sample(16, path: "/tools/tie", bytes: threshold + 1),
        ]
        let entries = ProcessInventory.highMemoryEntries(processes: raw)
        XCTAssertEqual(entries.map(\.id), [10, 11, 12, 16])
        XCTAssertEqual(entries[0].title, "java")
        XCTAssertEqual(entries[0].category, .other)
        XCTAssertFalse(entries[0].canStop)
        XCTAssertEqual(entries[1].category, .vscode)
        XCTAssertNil(entries[1].cleanupSafetyReason)
        XCTAssertTrue(AssistantRanking.rank(entries: entries, activity: [:], protectedPIDs: [11],
                                            thresholds: .init()).allSatisfy { !$0.eligible })
    }

    func testCleanupSafetyUsesAnAllowlistRatherThanCategoryOrIdleAssumptions() {
        let raw = [
            sample(10, path: "/Applications/Google Chrome.app/Contents/Helpers/chrome_crashpad_handler"),
            sample(11, path: "/Applications/Visual Studio Code.app/Contents/Helpers/crashpad_handler"),
            sample(12, path: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Helper (Renderer)"),
            sample(13, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Code"),
            sample(14, path: "/tools/claude"),
            sample(15, path: "/tools/codex"),
            sample(16, path: "/usr/local/bin/node", ports: [3000]),
            sample(17, path: "/System/Applications/Safari.app/Contents/MacOS/Safari"),
            sample(18, path: "/System/Library/Frameworks/WebKit.framework/com.apple.WebKit.WebContent"),
            sample(19, parent: 13, path: "/tools/chrome_crashpad_handler"),
            sample(20, path: "/Applications/Google Chrome.app/Contents/Helpers/chrome_crashpad_handler", ports: [3000]),
        ]
        let entries = ProcessInventory.entries(processes: raw)
        XCTAssertEqual(Set(entries.filter { $0.cleanupSafetyReason != nil }.map(\.id)), [10, 11])
        let ranked = AssistantRanking.rank(entries: entries,
            activity: Dictionary(uniqueKeysWithValues: raw.map { ($0.pid,
                ProcessActivity(idleSeconds: 86_400, cpuPercent: 0, reliable: true, reason: "quiet")) }),
            protectedPIDs: [], thresholds: AssistantThresholds(idleMinutes: 1, memoryMiB: 16, score: 16))
        // Tiny fixtures stay below memory thresholds; unknown workloads also fail the safety gate.
        XCTAssertTrue(ranked.filter { ![Int32(10), 11].contains($0.id) }.allSatisfy {
            !$0.cleanupAllowed && !$0.meetsDisplayThresholds && !$0.eligible
        })
    }

    func testLocalhostManualStopDoesNotRequireIdleOrMemoryThresholds() throws {
        let entries = ProcessInventory.entries(processes: [
            sample(10, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Code"),
            sample(11, parent: 10, path: "/opt/homebrew/bin/node", ports: [3000, 5173], bytes: 1),
            sample(12, path: "/System/Library/CoreServices/server", ports: [5000]),
            sample(13, path: "/usr/libexec/server", ports: [5001]),
            sample(14, path: "/tools/codex", ports: [5002]),
            sample(15, path: "/System/Library/Frameworks/WebKit.framework/worker", ports: [5003]),
        ])
        XCTAssertEqual(entries.filter(\.canManuallyStopLocalhost).map(\.id), [11])
        let server = try XCTUnwrap(entries.first { $0.id == 11 })
        XCTAssertEqual(server.category, .localhost)
        XCTAssertNil(server.cleanupSafetyReason)
        XCTAssertTrue(server.detail.contains(":3000, :5173"))
        XCTAssertEqual(try XCTUnwrap(entries.first { $0.id == 14 }).requestLocalhostStop(), EBUSY)
    }

    func testClosedListenerCannotBeStoppedUsingStalePortEvidence() throws {
        let server = Process()
        server.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        server.arguments = ["-u", "-c", "import socket,sys,time; s=socket.socket(); s.bind(('127.0.0.1',0)); s.listen(); print('ready',flush=True); sys.stdin.readline(); s.close(); print('closed',flush=True); time.sleep(60)"]
        let input = Pipe(), output = Pipe()
        server.standardInput = input
        server.standardOutput = output
        server.standardError = FileHandle.nullDevice
        try server.run()
        defer { if server.isRunning { server.terminate(); server.waitUntilExit() } }
        XCTAssertFalse(output.fileHandleForReading.availableData.isEmpty)
        let live = try XCTUnwrap(ProcessSample.readAll()?.first { $0.pid == server.processIdentifier })
        let entry = try XCTUnwrap(ProcessInventory.entries(processes: [live]).first)
        XCTAssertTrue(entry.canManuallyStopLocalhost)
        input.fileHandleForWriting.write(Data("close\n".utf8))
        XCTAssertFalse(output.fileHandleForReading.availableData.isEmpty)
        XCTAssertEqual(entry.requestLocalhostStop(), EBUSY)
        XCTAssertEqual(entry.requestLocalhostStop(force: true), EBUSY)
        XCTAssertTrue(server.isRunning)
    }

    private func python(_ code: String) throws -> (Process, Pipe) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
        process.arguments = ["-u", "-c", code]
        let output = Pipe()
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        return (process, output)
    }

    func testNativeListenerDetectionAndStaleIdentityCannotStopAnotherProcess() throws {
        let (server, output) = try python("import socket,time; s=socket.socket(); s.bind(('127.0.0.1',0)); s.listen(); print(s.getsockname()[1],flush=True); time.sleep(60)")
        defer { if server.isRunning { server.terminate(); server.waitUntilExit() } }
        let portText = String(decoding: output.fileHandleForReading.availableData, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        let port = try XCTUnwrap(UInt16(portText))
        let live = try XCTUnwrap(ProcessSample.readAll()?.first { $0.pid == server.processIdentifier })
        XCTAssertTrue(live.listeningPorts.contains(port))
        XCTAssertEqual(ProcessInventory.entries(processes: [live]).first?.category, .localhost)
        let stale = ProcessSample(pid: live.pid, parentPID: live.parentPID, residentBytes: live.residentBytes,
                                  name: live.name, path: live.path, startSeconds: live.startSeconds + 1,
                                  startMicroseconds: live.startMicroseconds)
        XCTAssertEqual(stale.requestStop(), ESRCH)
        XCTAssertEqual(stale.requestLocalhostStop(), ESRCH)
        XCTAssertEqual(stale.terminationStatus(), ESRCH)
        XCTAssertEqual(live.terminationStatus(), 0)
        XCTAssertTrue(server.isRunning)
        let entry = try XCTUnwrap(ProcessInventory.entries(processes: [live]).first)
        XCTAssertEqual(entry.requestLocalhostStop(), 0)
        server.waitUntilExit()
        XCTAssertEqual(server.terminationReason, .uncaughtSignal)
        XCTAssertEqual(server.terminationStatus, SIGTERM)
        XCTAssertEqual(live.terminationStatus(), ESRCH)
    }

    func testForceStopOnlySignalsTheSelectedChild() throws {
        let (child, output) = try python("import signal,socket,time; signal.signal(signal.SIGTERM,signal.SIG_IGN); s=socket.socket(); s.bind(('127.0.0.1',0)); s.listen(); print('ready',flush=True); time.sleep(60)")
        defer { if child.isRunning { kill(child.processIdentifier, SIGKILL); child.waitUntilExit() } }
        XCTAssertFalse(output.fileHandleForReading.availableData.isEmpty)
        let live = try XCTUnwrap(ProcessSample.readAll()?.first { $0.pid == child.processIdentifier })
        var attempt = QuitAttempt(sample: live, now: 100)
        let entry = try XCTUnwrap(ProcessInventory.entries(processes: [live]).first)
        XCTAssertEqual(entry.requestLocalhostStop(), 0)
        XCTAssertTrue(child.isRunning)
        XCTAssertEqual(attempt.advance(now: 119.999, isRunning: live.terminationStatus() == 0), .waiting)
        XCTAssertEqual(attempt.advance(now: 120, isRunning: live.terminationStatus() == 0), .forceStop)
        XCTAssertEqual(entry.requestLocalhostStop(force: true), 0)
        child.waitUntilExit()
        XCTAssertEqual(child.terminationStatus, SIGKILL)
        XCTAssertEqual(attempt.advance(now: 120.25, isRunning: live.terminationStatus() == 0), .exited)
    }

    func testThisMonitorCannotSignalItself() throws {
        let own = try XCTUnwrap(ProcessSample.readAll()?.first { $0.pid == ProcessInfo.processInfo.processIdentifier })
        XCTAssertEqual(own.requestStop(force: true), EPERM)
    }
}
