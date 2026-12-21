import XCTest
@testable import RamCleanerCore

final class AgentActivityTests: XCTestCase {
    private func sample(_ pid: Int32 = 10, parent: Int32 = 1, path: String = "/tools/codex") -> ProcessSample {
        ProcessSample(pid: pid, parentPID: parent, residentBytes: 300 * 1_048_576,
            name: "worker", path: path, startSeconds: 100, startMicroseconds: 42,
            footprintBytes: 300 * 1_048_576, cpuNanoseconds: 0, diskReadBytes: 0, diskWrittenBytes: 0)
    }

    private func withReport(_ body: (URL, URL) throws -> Void) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        try body(directory, directory.appendingPathComponent("10.json"))
    }

    private func write(_ url: URL, overrides: [String: Any] = [:]) throws {
        var report: [String: Any] = ["version": 1, "pid": 10, "startSeconds": 100,
            "startMicroseconds": 42, "path": "/tools/codex", "provider": "codex", "uptime": 600,
            "chats": [["id": "thread_1", "state": "finished", "stateSinceUptime": 300],
                      ["id": "thread_2", "state": "waitingForApproval", "stateSinceUptime": 590]]]
        report.merge(overrides) { _, new in new }
        try JSONSerialization.data(withJSONObject: report).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    func testVSCodeForegroundDoesNotResetAgentOrDescendantIdleButStillProtectsThem() {
        let samples = [sample(1, path: "/Applications/Visual Studio Code.app/Contents/MacOS/Code"),
            sample(2, parent: 1, path: "/Applications/Visual Studio Code.app/Contents/Helpers/Code Helper"),
            sample(10, parent: 2), sample(11, parent: 10, path: "/tools/node"),
            sample(20, parent: 2, path: "/tools/claude"), sample(21, parent: 20, path: "/tools/python")]
        let protected: Set<Int32> = [1, 2, 10, 11, 20, 21]
        let foreground = AgentForegroundPolicy.activityPIDs(samples: samples, protectedPIDs: protected)
        XCTAssertEqual(foreground, [1, 2])
        var tracker = ActivityTracker()
        var activity: [Int32: ProcessActivity] = [:]
        for tick in 0...60 {
            activity = tracker.update(samples: samples, foregroundPIDs: foreground, now: Double(tick) * 10)
        }
        XCTAssertEqual(activity[10]?.idleSeconds, 600)
        XCTAssertEqual(activity[20]?.idleSeconds, 600)
        XCTAssertEqual(activity[11]?.idleSeconds, 600)
        XCTAssertEqual(activity[2]?.idleSeconds, 0)
        let ranked = AssistantRanking.rank(entries: ProcessInventory.entries(processes: samples),
            activity: activity, protectedPIDs: protected, thresholds: .init())
        XCTAssertTrue(ranked.allSatisfy { !$0.eligible })
        // Real worker activity still resets the estimate while the editor is foreground.
        let busy = ProcessSample(pid: 10, parentPID: 2, residentBytes: 300 * 1_048_576,
            name: "codex", path: "/tools/codex", startSeconds: 100, startMicroseconds: 42,
            footprintBytes: 300 * 1_048_576, cpuNanoseconds: 0, diskReadBytes: 1_048_576, diskWrittenBytes: 0)
        let updated = tracker.update(samples: samples.filter { $0.pid != 10 } + [busy],
                                     foregroundPIDs: foreground, now: 610)
        XCTAssertEqual(updated[10]?.idleSeconds, 0)
    }

    func testSharedHostReportsIndividualStatesAndMemoryOnlyOnce() throws {
        try withReport { directory, url in
            try write(url)
            let samples = [sample(), sample(11, parent: 10, path: "/tools/node")]
            let entries = AgentActivityBridge.applying(to: ProcessInventory.entries(processes: samples),
                samples: samples, directory: directory, now: 600)
            XCTAssertTrue(entries.allSatisfy { $0.agentActivity?.connected == true })
            let hosts = AgentHostSummary.group(entries: entries)
            XCTAssertEqual(hosts.count, 1)
            XCTAssertEqual(hosts[0].footprintBytes, 600 * 1_048_576)
            XCTAssertEqual(hosts[0].processCount, 2)
            XCTAssertEqual(hosts[0].reviewableChats(now: 600).map(\.id), ["thread_1"])
            let ranked = AssistantRanking.rank(entries: entries,
                activity: [10: .init(idleSeconds: 600, cpuPercent: 0, reliable: true, reason: "quiet")],
                protectedPIDs: [], thresholds: .init())
            XCTAssertFalse(ranked.first { $0.id == 10 }!.eligible)
        }
    }

    func testStoppableIdleChatsRequireFinishedStateIdleTimeAndControl() throws {
        try withReport { directory, url in
            try write(url, overrides: ["controlToken": String(repeating: "a", count: 32), "chats": [
                ["id": "old", "state": "finished", "stateSinceUptime": 0, "canStop": true],
                ["id": "recent", "state": "finished", "stateSinceUptime": 300, "canStop": true],
                ["id": "observer", "state": "finished", "stateSinceUptime": 0],
                ["id": "waiting", "state": "waitingForInput", "stateSinceUptime": 0, "canStop": true]]])
            let entries = AgentActivityBridge.applying(to: ProcessInventory.entries(processes: [sample()]),
                samples: [sample()], directory: directory, now: 600)
            let host = try XCTUnwrap(AgentHostSummary.group(entries: entries, now: 600).first)
            XCTAssertEqual(host.stoppableIdleChats(minimumIdleSeconds: 600, now: 600).map(\.id), ["old"])
            XCTAssertEqual(host.stoppableIdleChats(minimumIdleSeconds: 300, now: 600).map(\.id), ["old", "recent"])
        }
    }

    func testUnknownClaudeChatIsStoppableOnlyAloneAndAfterAllItsProcessesAreQuiet() {
        let unknown = AgentChat(id: "chat", state: .unknown, stateSinceUptime: 0, canStop: false)
        let claude = AgentActivity(provider: .claude, hostPID: 20, chats: [unknown], connected: true)
        XCTAssertTrue(claude.canStopUnknownClaudeChat(unknown))
        XCTAssertFalse(claude.canStop(unknown))
        let finished = AgentChat(id: "chat", state: .finished, stateSinceUptime: 0)
        XCTAssertFalse(AgentActivity(provider: .claude, hostPID: 20, chats: [finished], connected: true)
            .canStopUnknownClaudeChat(finished))
        XCTAssertFalse(AgentActivity(provider: .codex, hostPID: 20, chats: [unknown], connected: true)
            .canStopUnknownClaudeChat(unknown))
        XCTAssertFalse(AgentActivity(provider: .claude, hostPID: 20, chats: [unknown], connected: false)
            .canStopUnknownClaudeChat(unknown))
        let other = AgentChat(id: "other", state: .unknown, stateSinceUptime: 0)
        XCTAssertFalse(AgentActivity(provider: .claude, hostPID: 20, chats: [unknown, other], connected: true)
            .canStopUnknownClaudeChat(unknown))

        let host = AgentHostSummary(sample: sample(20, path: "/tools/claude"), activity: claude,
            footprintBytes: 1, processCount: 2, memberPIDs: [20, 21])
        func quiet(_ seconds: TimeInterval, reliable: Bool = true) -> ProcessActivity {
            ProcessActivity(idleSeconds: seconds, cpuPercent: 0, reliable: reliable, reason: "")
        }
        XCTAssertEqual(host.stoppableUnknownChats(processActivity: [20: quiet(900), 21: quiet(700)],
            minimumQuietSeconds: 600).map(\.id), ["chat"])
        XCTAssertEqual(host.quietSeconds(processActivity: [20: quiet(900), 21: quiet(700)]), 700)
        // A busy worker, a missing observation or an unreliable one keeps the chat.
        XCTAssertTrue(host.stoppableUnknownChats(processActivity: [20: quiet(900), 21: quiet(30)],
            minimumQuietSeconds: 600).isEmpty)
        XCTAssertNil(host.quietSeconds(processActivity: [20: quiet(900)]))
        XCTAssertNil(host.quietSeconds(processActivity: [20: quiet(900), 21: quiet(900, reliable: false)]))
    }

    func testStaleFutureRecycledAndMalformedReportsAreUnknown() throws {
        try withReport { directory, url in
            XCTAssertFalse(AgentActivityBridge.read(sample(), directory: directory, now: 600)!.connected)
            for override: [String: Any] in [["version": 2], ["pid": 11], ["startSeconds": 101],
                ["startMicroseconds": 43], ["path": "/other/codex"], ["provider": "claude"],
                ["uptime": 584], ["uptime": 601],
                ["chats": [["id": "thread_1", "state": "finished", "stateSinceUptime": 601]]],
                ["chats": [["id": "bad/id", "state": "finished", "stateSinceUptime": 300]]],
                ["chats": [["id": "same", "state": "finished", "stateSinceUptime": 300],
                           ["id": "same", "state": "finished", "stateSinceUptime": 300]]]] {
                try write(url, overrides: override)
                XCTAssertFalse(AgentActivityBridge.read(sample(), directory: directory, now: 600)!.connected)
            }
            try write(url)
            XCTAssertTrue(AgentActivityBridge.read(sample(), directory: directory, now: 615)!.connected)
            XCTAssertFalse(AgentActivityBridge.read(sample(), directory: directory, now: 615.01)!.connected)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
            XCTAssertFalse(AgentActivityBridge.read(sample(), directory: directory, now: 600)!.connected)
            try FileManager.default.removeItem(at: url)
            let target = directory.appendingPathComponent("target.json")
            try write(target)
            try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
            XCTAssertFalse(AgentActivityBridge.read(sample(), directory: directory, now: 600)!.connected)
        }
    }

    func testAgentMetadataIsOptionalInOlderHistory() throws {
        let entry = ProcessInventory.entries(processes: [sample()])[0]
        let opportunity = AssistantRanking.rank(entries: [entry], activity: [:], protectedPIDs: [], thresholds: .init())[0]
        let data = try JSONEncoder().encode(HistoricalProcess(opportunity, protectedPIDs: [], grant: nil))
        let decoded = try JSONDecoder().decode(HistoricalProcess.self, from: data)
        XCTAssertNil(decoded.agentActivity)
    }

    func testStopRequiresFreshCapabilityAndHistoryDoesNotSaveTheControlToken() throws {
        try withReport { directory, url in
            let token = String(repeating: "a", count: 32)
            let chat: [String: Any] = ["id": "thread_1", "state": "finished", "stateSinceUptime": 300, "canStop": true]
            try write(url, overrides: ["chats": [chat]])
            let observerOnly = AgentActivityBridge.read(sample(), directory: directory, now: 600)!
            XCTAssertFalse(observerOnly.canStop(observerOnly.chats[0]))
            try write(url, overrides: ["chats": [chat], "controlToken": token])
            let activity = AgentActivityBridge.read(sample(), directory: directory, now: 600)!
            XCTAssertTrue(activity.canStop(activity.chats[0]))
            XCTAssertFalse(AgentActivityBridge.read(sample(), directory: directory, now: 616)!.connected)
            let entries = AgentActivityBridge.applying(to: ProcessInventory.entries(processes: [sample()]),
                samples: [sample()], directory: directory, now: 600)
            let opportunity = AssistantRanking.rank(entries: entries, activity: [:], protectedPIDs: [], thresholds: .init())[0]
            let data = try JSONEncoder().encode(HistoricalProcess(opportunity, protectedPIDs: [], grant: nil))
            XCTAssertFalse(String(decoding: data, as: UTF8.self).contains(token))
            let historical = try JSONDecoder().decode(HistoricalProcess.self, from: data)
            XCTAssertEqual(historical.agentActivity?.chats[0].id, "thread_1")
            XCTAssertNil(historical.agentActivity?.controlToken)
        }
    }
}
