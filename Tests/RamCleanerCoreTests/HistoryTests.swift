import XCTest
@testable import RamCleanerCore

final class HistoryTests: XCTestCase {
    private var directory: URL!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private var database: URL { directory.appendingPathComponent("history.sqlite3") }
    override func setUpWithError() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("ramcleaner-history-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try FileManager.default.removeItem(at: directory) }

    private func record(at date: Date? = nil, usedMiB: UInt64 = 1024, pressure: MemoryPressure = .normal,
                        event: HistoryEvent? = nil, missingMemory: Bool = false) -> HistoryRecord {
        let date = date ?? now
        let memory = missingMemory ? nil : MemorySnapshot(date: date, total: 8192 * 1_048_576,
            used: usedMiB * 1_048_576, compressed: 512 * 1_048_576, wired: 256 * 1_048_576,
            cached: 1024 * 1_048_576, swapUsed: 2048 * 1_048_576, pressure: pressure)
        let sample = ProcessSample(pid: 10, parentPID: 1, residentBytes: 100 * 1_048_576,
            name: "codex", path: "/tools/codex", startSeconds: 100,
            project: "private-project-name", footprintBytes: 200 * 1_048_576,
            cpuNanoseconds: 10, diskReadBytes: 20, diskWrittenBytes: 30)
        let ranked = AssistantRanking.rank(entries: ProcessInventory.entries(processes: [sample]),
            activity: [10: ProcessActivity(idleSeconds: 600, cpuPercent: 0, reliable: true, reason: "quiet")],
            protectedPIDs: [], thresholds: AssistantThresholds())
        return HistoryRecord(sessionID: "session-one", date: date, uptime: 600, memory: memory,
            processReadFailed: missingMemory, readableProcessCount: missingMemory ? nil : 100,
            rules: HistoryRules(thresholds: AssistantThresholds(), enabled: true, automaticEnabled: false, popupsEnabled: true),
            processes: missingMemory || event != nil ? [] : ranked.map { HistoricalProcess($0, protectedPIDs: [], grant: nil) },
            event: event)
    }

    private func exported(_ url: URL) throws -> [HistoryRecord] {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let data = try Data(contentsOf: url)
        return try data.split(separator: 10).map { try decoder.decode(HistoryRecord.self, from: Data($0)) }
    }

    func testCommittedHistorySurvivesReopeningAndExportsHiddenProcesses() async throws {
        let first = HistoryStore(url: database)
        try await first.append(record(), now: now)
        try await first.checkpoint()
        let reopened = HistoryStore(url: database)
        let summary = try await reopened.summary(now: now)
        XCTAssertEqual(summary.samples, 1)
        let export = directory.appendingPathComponent("export.jsonl")
        try await reopened.export(to: export, now: now)
        let saved = try XCTUnwrap(exported(export).first)
        XCTAssertEqual(saved.sessionID, "session-one")
        XCTAssertEqual(saved.schemaVersion, 2, "Version 1 means CPU values in Mach ticks")
        XCTAssertEqual(saved.memory?.used, 1024 * 1_048_576)
        let process = try XCTUnwrap(saved.processes.first)
        XCTAssertEqual(process.identity.pid, 10)
        XCTAssertEqual(process.identity.seconds, 100)
        XCTAssertEqual(process.category, .codex)
        XCTAssertFalse(process.eligible)
        XCTAssertTrue(process.decisionReason.contains("Cannot establish"))
        XCTAssertEqual(process.footprintBytes, 200 * 1_048_576)
        XCTAssertEqual(process.diskWrittenBytes, 30)
        XCTAssertFalse(String(decoding: try Data(contentsOf: export), as: UTF8.self).contains("private-project-name"))
        let attributes = try FileManager.default.attributesOfItem(atPath: database.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testSummaryExcludesEventReadingsAndMissingDataFromMemoryAggregates() async throws {
        let store = HistoryStore(url: database)
        try await store.append(record(usedMiB: 1024), now: now)
        try await store.append(record(usedMiB: 2048, pressure: .critical), now: now)
        try await store.append(record(missingMemory: true), now: now)
        let event = HistoryEvent(kind: .manualQuitFinished, message: "Exited", actionID: "attempt-one", result: 0, outcome: .exited)
        try await store.append(record(usedMiB: 8000, event: event), now: now)
        let summary = try await store.summary(now: now)
        XCTAssertEqual(summary.records, 4)
        XCTAssertEqual(summary.samples, 3)
        XCTAssertEqual(summary.events, 1)
        XCTAssertEqual(summary.averageUsedBytes, 1536 * 1_048_576)
        XCTAssertEqual(summary.peakUsedBytes, 2048 * 1_048_576)
        XCTAssertEqual(summary.pressureSampleCounts, ["normal": 1, "critical": 1])
        let url = directory.appendingPathComponent("data.jsonl")
        try await store.export(to: url, now: now)
        let rows = try exported(url)
        XCTAssertNil(rows[2].memory)
        XCTAssertTrue(rows[2].processReadFailed)
        XCTAssertTrue(rows[2].processes.isEmpty)
        XCTAssertEqual(rows[3].event?.actionID, "attempt-one")
        XCTAssertEqual(rows[3].event?.outcome, .exited)
        XCTAssertFalse(rows[3].rules.snoozed)
    }

    func testRetentionRemovesExpiredRecordsAndSizeLimitKeepsNewest() async throws {
        let store = HistoryStore(url: database, retentionDays: 1, maximumPayloadBytes: 1600)
        let old = now.addingTimeInterval(-2 * 86_400)
        try await store.append(record(at: old), now: old)
        for index in 0..<10 {
            try await store.append(record(at: now.addingTimeInterval(Double(index))), now: now)
        }
        let summary = try await store.summary(now: now)
        XCTAssertLessThanOrEqual(summary.compressedPayloadBytes, 1600)
        XCTAssertGreaterThan(summary.records, 0)
        XCTAssertLessThan(summary.records, 10)
        XCTAssertEqual(summary.newest, now.addingTimeInterval(9))
        let oldest = try XCTUnwrap(summary.oldest)
        XCTAssertGreaterThanOrEqual(oldest, now)
        let later = try await store.summary(now: now.addingTimeInterval(2 * 86_400))
        XCTAssertEqual(later.records, 0)
        XCTAssertEqual(later.compressedPayloadBytes, 0)
    }

    func testMultipleConnectionsShareSizeAccountingAndClearResetsIt() async throws {
        let first = HistoryStore(url: database, maximumPayloadBytes: 1600)
        let second = HistoryStore(url: database, maximumPayloadBytes: 1600)
        for index in 0..<10 {
            let store = index.isMultiple(of: 2) ? first : second
            try await store.append(record(at: now.addingTimeInterval(Double(index))), now: now)
        }
        let summary = try await first.summary(now: now)
        XCTAssertLessThanOrEqual(summary.compressedPayloadBytes, 1600)
        try await second.clear()
        let cleared = try await first.summary(now: now)
        XCTAssertEqual(cleared.records, 0)
        XCTAssertEqual(cleared.compressedPayloadBytes, 0)
        try await first.append(record(), now: now)
        let resumed = try await second.summary(now: now)
        XCTAssertEqual(resumed.samples, 1)
    }

    func testExportReplacesExistingFileAndCannotOverwriteDatabase() async throws {
        let store = HistoryStore(url: database)
        try await store.append(record(), now: now)
        let export = directory.appendingPathComponent("existing.jsonl")
        try Data("old export".utf8).write(to: export)
        try await store.export(to: export, now: now)
        XCTAssertEqual(try exported(export).count, 1)
        do {
            try await store.export(to: database, now: now)
            XCTFail("Export must not overwrite the database")
        } catch { XCTAssertTrue(error.localizedDescription.contains("outside the history database")) }
        let summary = try await store.summary(now: now)
        XCTAssertEqual(summary.samples, 1)
    }

    func testOversizedRecordAndStorageFailureDoNotCorruptCommittedData() async throws {
        let store = HistoryStore(url: database)
        try await store.append(record(), now: now)
        do {
            try await store.append(record(event: HistoryEvent(kind: .settingsChanged,
                message: String(repeating: "x", count: 2 * 1_048_576))), now: now)
            XCTFail("Oversized history record should be rejected")
        } catch { XCTAssertTrue(error.localizedDescription.contains("2 MiB")) }
        let summary = try await store.summary(now: now)
        XCTAssertEqual(summary.samples, 1)
        let file = directory.appendingPathComponent("file")
        try Data("file".utf8).write(to: file)
        let invalid = HistoryStore(url: file.appendingPathComponent("history.sqlite3"))
        do {
            try await invalid.append(record(), now: now)
            XCTFail("An unavailable directory should produce a saving error")
        } catch { XCTAssertFalse(error.localizedDescription.isEmpty) }
    }

    func testSamplingRecordsThirtySecondCadencePressureChangesFailuresAndResume() {
        var policy = HistorySamplingPolicy()
        XCTAssertTrue(policy.shouldRecord(now: 100, pressure: .normal, processReadFailed: false))
        XCTAssertFalse(policy.shouldRecord(now: 101, pressure: .normal, processReadFailed: false))
        XCTAssertFalse(policy.shouldRecord(now: 129, pressure: .normal, processReadFailed: false))
        XCTAssertTrue(policy.shouldRecord(now: 130, pressure: .normal, processReadFailed: false))
        XCTAssertTrue(policy.shouldRecord(now: 131, pressure: .warning, processReadFailed: false))
        XCTAssertTrue(policy.shouldRecord(now: 132, pressure: .warning, processReadFailed: true))
        XCTAssertFalse(policy.shouldRecord(now: 133, pressure: .warning, processReadFailed: true))
        XCTAssertTrue(policy.shouldRecord(now: 134, pressure: .warning, processReadFailed: false))
        XCTAssertTrue(policy.shouldRecord(now: 135, pressure: nil, processReadFailed: false))
        XCTAssertTrue(policy.shouldRecord(now: 10, pressure: nil, processReadFailed: false))
        policy.reset()
        XCTAssertTrue(policy.shouldRecord(now: 11, pressure: nil, processReadFailed: false))
    }
}
