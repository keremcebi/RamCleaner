import XCTest
@testable import RamCleanerCore

final class ClaudeAdvisorTests: XCTestCase {
    private let memory = MemorySnapshot(date: Date(timeIntervalSince1970: 0), total: 16384 * 1_048_576,
        used: 12000 * 1_048_576, compressed: 2048 * 1_048_576, wired: 1024 * 1_048_576,
        cached: 1024 * 1_048_576, swapUsed: 512 * 1_048_576, pressure: .warning)

    private func opportunity(pid: Int32, mib: UInt64 = 300, reliable: Bool = true) -> OptimizationOpportunity {
        let sample = ProcessSample(pid: pid, parentPID: 1, residentBytes: mib * 1_048_576, name: "test",
            path: "/Applications/Google Chrome.app/Contents/Helpers/chrome_crashpad_handler", startSeconds: 100,
            project: "/Users/someone/Projects/demo", footprintBytes: mib * 1_048_576, cpuNanoseconds: 1_000_000,
            diskReadBytes: 0, diskWrittenBytes: 0)
        return AssistantRanking.rank(entries: ProcessInventory.entries(processes: [sample]), activity: [pid:
            ProcessActivity(idleSeconds: 600, cpuPercent: 0, reliable: reliable, reason: "test")],
            protectedPIDs: [], thresholds: AssistantThresholds()).first!
    }

    private func build(_ opportunities: [OptimizationOpportunity], now: Date = Date(timeIntervalSince1970: 1000))
        -> (AdvisorSnapshot, AdvisorRefTable) {
        var builder = AdvisorSnapshotBuilder(now: now, home: "/Users/someone")
        opportunities.forEach { builder.addProcess($0) }
        return builder.build(memory: memory, userNote: "Only working on RamCleaner")
    }

    private func report(_ json: String) throws -> AdvisorReport {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(AdvisorReport.self, from: Data(json.utf8))
    }

    func testSnapshotUsesOpaqueRefsAndRedactsHome() throws {
        let (snapshot, table) = build([opportunity(pid: 10), opportunity(pid: 11, reliable: false)])
        XCTAssertEqual(table.refs, ["p1", "p2"])
        XCTAssertEqual(snapshot.items[0].project, "~/Projects/demo")
        XCTAssertEqual(snapshot.items[0].allowedActions, [.quitProcess])
        XCTAssertNil(snapshot.items[1].idleMinutes, "Unreliable idle must not be sent as a number")
        XCTAssertEqual(snapshot.items[1].allowedActions, [])
        XCTAssertNotNil(snapshot.items[1].blockedReason)

        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let json = String(decoding: try encoder.encode(snapshot), as: UTF8.self)
        XCTAssertTrue(json.contains("\"allowed_actions\""))
        XCTAssertFalse(json.contains("\"pid\""), "PIDs are never sent")
        XCTAssertFalse(json.contains("/Users/someone"))
    }

    func testSchemaRestrictsRefsToSnapshot() throws {
        let (_, table) = build([opportunity(pid: 10)])
        let data = try JSONEncoder().encode(AdvisorSchema.report(refs: table.refs))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertTrue(text.contains("\"enum\":[\"p1\"]"))
        XCTAssertTrue(text.contains("\"quit_process\""))
        // Every ref is a required key, so the model cannot answer for only some items.
        let schema = try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        let items = (schema["properties"] as? [String: Any])?["items"] as? [String: Any]
        XCTAssertEqual(items?["required"] as? [String], ["p1"])
        XCTAssertNotNil((schema["$defs"] as? [String: Any])?["verdict"])
    }

    func testReportDecodesItemsKeyedByRefInRefOrder() throws {
        let json = """
        {"summary":"s","plan":["p10"],"items":{
          "p10":{"verdict":"stop","action":"quit_process","confidence":"high","explanation":"ten"},
          "p2":{"verdict":"keep","action":"none","confidence":"low","explanation":"two"}}}
        """
        let report = try JSONDecoder().decode(AdvisorReport.self, from: Data(json.utf8))
        XCTAssertEqual(report.items.map(\.ref), ["p2", "p10"])
        XCTAssertEqual(report.items.last?.explanation, "ten")
        XCTAssertEqual(report.plan, ["p10"])
    }

    func testResolverGatesActions() throws {
        let (_, table) = build([opportunity(pid: 10), opportunity(pid: 11, reliable: false), opportunity(pid: 12)])
        let r = try report("""
        {"summary":"s","plan":["p1","p2","p9","p1","p3"],"items":[
          {"ref":"p1","verdict":"stop","action":"quit_process","confidence":"high","explanation":"a"},
          {"ref":"p2","verdict":"stop","action":"quit_process","confidence":"high","explanation":"b"},
          {"ref":"p3","verdict":"stop","action":"quit_process","confidence":"high","explanation":"c"},
          {"ref":"p9","verdict":"stop","action":"quit_process","confidence":"high","explanation":"unknown"},
          {"ref":"p1","verdict":"keep","action":"none","confidence":"low","explanation":"duplicate"}
        ]}
        """)
        let gone = table.records["p3"]!.target
        let resolution = AdvisorResolver.resolve(r, table: table, now: table.takenAt.addingTimeInterval(10)) {
            $0 == gone ? [] : [.quitProcess]
        }
        XCTAssertEqual(resolution.suggestions.map(\.ref), ["p1", "p2", "p3"])
        let blocked = AdvisorResolver.resolve(try report("""
        {"summary":"s","plan":[],"items":[{"ref":"p2","verdict":"stop","action":"none","confidence":"low","explanation":"b"}]}
        """), table: table, now: table.takenAt) { _ in [] }
        XCTAssertEqual(blocked.suggestions.first?.disabledReason, "RamCleaner can't stop this item from here")
        XCTAssertTrue(resolution.suggestions[0].actionable)
        XCTAssertFalse(resolution.suggestions[1].actionable, "Not allowed at snapshot time")
        XCTAssertTrue(resolution.suggestions[0].hadChoice)
        XCTAssertFalse(resolution.suggestions[1].hadChoice, "Claude had no action to choose for p2")
        XCTAssertFalse(resolution.suggestions[2].actionable, "Changed since analysis")
        XCTAssertEqual(resolution.plan.map(\.ref), ["p1"])
        XCTAssertEqual(resolution.planBytes, 300 * 1_048_576)

        let stale = AdvisorResolver.resolve(r, table: table, now: table.takenAt.addingTimeInterval(600)) { _ in [.quitProcess] }
        XCTAssertTrue(stale.plan.isEmpty)
    }

    func testGainedActionsDetectsNewlyStoppableItems() {
        let (_, blocked) = build([opportunity(pid: 10, reliable: false)])
        let (_, allowed) = build([opportunity(pid: 10)])
        let (_, withNew) = build([opportunity(pid: 10), opportunity(pid: 12)])
        XCTAssertTrue(blocked.gainedActions(in: allowed), "Same process can now be stopped")
        XCTAssertFalse(allowed.gainedActions(in: blocked), "Losing an action is not a reason to rerun")
        XCTAssertFalse(allowed.gainedActions(in: allowed))
        XCTAssertTrue(allowed.gainedActions(in: withNew), "A new stoppable process")
        XCTAssertFalse(withNew.gainedActions(in: allowed))
    }

    func testRequestShapeAndResponseParsing() throws {
        let (snapshot, table) = build([opportunity(pid: 10)])
        let request = try AdvisorAPI.makeRequest(snapshot: snapshot, table: table, apiKey: "k")
        XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "k")
        let body = try XCTUnwrap(request.httpBody.flatMap { try JSONSerialization.jsonObject(with: $0) as? [String: Any] })
        XCTAssertEqual(body["model"] as? String, "claude-haiku-5-5")
        XCTAssertNil(body["fallbacks"], "Haiku 5.5 has no server-side fallback")
        XCTAssertNil(request.value(forHTTPHeaderField: "anthropic-beta"))
        XCTAssertNil(body["thinking"])
        let format = (body["output_config"] as? [String: Any])?["format"] as? [String: Any]
        XCTAssertEqual(format?["type"] as? String, "json_schema")

        let report = """
        {\\"summary\\":\\"ok\\",\\"items\\":[],\\"plan\\":[]}
        """
        let ok = Data("{\"content\":[{\"type\":\"text\",\"text\":\"\(report)\"}],\"stop_reason\":\"end_turn\"}".utf8)
        XCTAssertEqual(try AdvisorAPI.parseResponse(ok, status: 200).summary, "ok")

        let refused = Data("{\"content\":[],\"stop_reason\":\"refusal\",\"stop_details\":{\"explanation\":\"x\"}}".utf8)
        XCTAssertThrowsError(try AdvisorAPI.parseResponse(refused, status: 200)) {
            XCTAssertEqual($0 as? AdvisorError, .refusal("x"))
        }
        XCTAssertThrowsError(try AdvisorAPI.parseResponse(Data("{}".utf8), status: 429))
    }

    func testPlaceholderExplanationsAreDropped() throws {
        for junk in ["x", " - ", "n/a", "N/A.", "none", "TBD", "...", ""] {
            XCTAssertEqual(AdvisorReport.cleanExplanation(junk), "", junk)
        }
        XCTAssertEqual(AdvisorReport.cleanExplanation("  Idle Gradle daemon; Gradle restarts it. "),
                       "Idle Gradle daemon; Gradle restarts it.")

        let json = """
        {"summary":"s","plan":[],"items":{
          "p1":{"verdict":"ask_user","action":"none","confidence":"low","explanation":"x"},
          "p2":{"verdict":"keep","action":"none","confidence":"low","explanation":"Your editor's language server."}}}
        """
        let report = try JSONDecoder().decode(AdvisorReport.self, from: Data(json.utf8))
        XCTAssertEqual(report.items.map(\.explanation), ["", "Your editor's language server."])
    }

    func testReportWithOnlyPlaceholderExplanationsIsInvalid() {
        let report = """
        {\\"summary\\":\\"s\\",\\"plan\\":[],\\"items\\":{\\"p1\\":{\\"verdict\\":\\"ask_user\\",\\"action\\":\\"none\\",\\"confidence\\":\\"low\\",\\"explanation\\":\\"x\\"}}}
        """
        let data = Data("{\"content\":[{\"type\":\"text\",\"text\":\"\(report)\"}],\"stop_reason\":\"end_turn\"}".utf8)
        XCTAssertThrowsError(try AdvisorAPI.parseResponse(data, status: 200)) {
            guard case .invalidReport = $0 as? AdvisorError else { return XCTFail("\($0)") }
        }
    }

    private func advItem(_ ref: String, _ title: String, kind: AdvisorItem.Kind = .process, category: String = "Process",
                         context: String = "", project: String? = nil, cpu: Double? = 0, age: Int? = 100,
                         allowed: [AdvisorAction] = [], blocked: String? = nil) -> AdvisorItem {
        AdvisorItem(ref: ref, kind: kind, category: category, title: title, context: context, executable: title,
                    project: project, memoryMb: 100, processCount: nil, cpuPercent: cpu, idleMinutes: 60,
                    ageMinutes: age, listeningPorts: [], memoryTrendMbPerHour: nil, agentState: nil,
                    allowedActions: allowed, blockedReason: blocked)
    }

    func testRelationsLinkSimulatorToRecentXcodeSession() {
        let items = AdvisorRelations.annotate([
            advItem("p1", "iPhone 17 Pro", kind: .simulator, category: "iOS Simulator", allowed: [.shutdownSimulator]),
            advItem("p2", "lldb-rpc-server", context: "Started by Xcode.", age: 3, blocked: "Read only"),
            advItem("p3", "SourceKitService", context: "Started by Xcode.", age: 300, blocked: "Read only"),
        ])
        XCTAssertEqual(items[0].related, "Xcode started lldb-rpc-server (p2) 3 minutes ago while this simulator was running.")
        XCTAssertNil(items[1].related, "only stoppable items are annotated")
    }

    func testRelationsLinkSameProjectAndForeground() {
        let items = AdvisorRelations.annotate([
            advItem("p1", "Gradle daemon", project: "revive_ai", allowed: [.stopGradleDaemon]),
            advItem("p2", "vite", project: "Revive_AI ", cpu: 4, allowed: [.stopServer]),
            advItem("p3", "Gradle daemon", project: "old-prototype", allowed: [.stopGradleDaemon]),
        ], foregroundApp: "Android Studio", foregroundProject: "revive_ai")
        XCTAssertEqual(items[0].related,
                       "The foreground app, Android Studio, has revive_ai open. vite (p2) in the same project is active.")
        XCTAssertNil(items[2].related, "an unrelated idle project gets no facts")
    }

    func testRelationsAreSentInSnapshot() throws {
        var builder = AdvisorSnapshotBuilder(now: Date(timeIntervalSince1970: 1000), home: "/Users/someone")
        builder.addProcess(opportunity(pid: 10))
        let (snapshot, _) = builder.build(memory: memory, foregroundApp: "Code", foregroundProject: "/Users/someone/Projects/demo")
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        let json = String(decoding: try encoder.encode(snapshot), as: UTF8.self)
        XCTAssertTrue(json.contains("\"related\":\"The foreground app, Code, has"), json)
    }
}
