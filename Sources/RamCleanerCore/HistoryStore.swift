import Foundation
import CSQLite

public struct HistorySummary: Codable, Sendable {
    public let records: Int
    public let samples: Int
    public let events: Int
    public let oldest: Date?
    public let newest: Date?
    public let compressedPayloadBytes: Int64
    public let averageUsedBytes: Double?
    public let peakUsedBytes: UInt64?
    public let peakCompressedBytes: UInt64?
    public let peakSwapBytes: UInt64?
    public let pressureSampleCounts: [String: Int]
}

public struct HistoryStoreError: LocalizedError, Sendable {
    public let message: String
    public var errorDescription: String? { message }
}

/// Serial disk work runs outside the main actor. SQLite transactions survive interrupted writes.
public actor HistoryStore {
    public static let directory = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Application Support/RamCleaner/History", isDirectory: true)
    public static let databaseURL = directory.appendingPathComponent("history.sqlite3")
    public static let retentionDays = 30
    public static let maximumPayloadBytes: Int64 = 128 * 1_048_576
    private let url: URL
    private let retention: TimeInterval
    private let budget: Int64
    private var database: OpaquePointer?
    private let encoder: JSONEncoder
    private let maximumRecordBytes = 2 * 1_048_576
    private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    public init(url: URL = databaseURL, retentionDays: Int = retentionDays,
                maximumPayloadBytes: Int64 = maximumPayloadBytes) {
        self.url = url; retention = Double(max(1, retentionDays)) * 86_400
        budget = max(1, maximumPayloadBytes)
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    }

    deinit { if let database { sqlite3_close(database) } }

    private func failure(_ context: String) -> HistoryStoreError {
        let detail = database.map { String(cString: sqlite3_errmsg($0)) } ?? "Database unavailable"
        return HistoryStoreError(message: "\(context): \(detail)")
    }

    private func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw failure("History operation failed") }
    }

    private func statement<T>(_ sql: String, _ body: (OpaquePointer) throws -> T) throws -> T {
        var prepared: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &prepared, nil) == SQLITE_OK, let prepared else {
            throw failure("Cannot prepare history query")
        }
        defer { sqlite3_finalize(prepared) }
        return try body(prepared)
    }

    private func scalar(_ sql: String) throws -> Int64 {
        try statement(sql) {
            guard sqlite3_step($0) == SQLITE_ROW else { throw failure("Cannot read history statistics") }
            return sqlite3_column_int64($0, 0)
        }
    }

    private func open() throws {
        guard database == nil else { return }
        let manager = FileManager.default
        let folder = url.deletingLastPathComponent()
        let folderExisted = manager.fileExists(atPath: folder.path)
        try manager.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if !folderExisted || folder.standardizedFileURL == Self.directory.standardizedFileURL {
            try manager.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)
        }
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(url.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard status == SQLITE_OK, let handle else {
            if let handle { sqlite3_close(handle) }
            throw HistoryStoreError(message: "Cannot open historical data (SQLite status \(status)).")
        }
        database = handle
        do {
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
            sqlite3_busy_timeout(handle, 2_000)
            let version = try scalar("PRAGMA user_version")
            guard version == 0 || version == 1 else {
                throw HistoryStoreError(message: "Historical data uses an unsupported schema version: \(version).")
            }
            try execute("PRAGMA auto_vacuum=INCREMENTAL")
            try execute("PRAGMA journal_mode=WAL")
            try execute("PRAGMA synchronous=NORMAL")
            try execute("PRAGMA cache_size=-1024")
            try execute("PRAGMA wal_autocheckpoint=64")
            try execute("PRAGMA max_page_count=65536")
            try execute("""
                BEGIN IMMEDIATE;
                CREATE TABLE IF NOT EXISTS records (
                    id INTEGER PRIMARY KEY, captured_at REAL NOT NULL, kind TEXT NOT NULL,
                    payload BLOB NOT NULL, payload_bytes INTEGER NOT NULL,
                    memory_used INTEGER, memory_compressed INTEGER, memory_swap INTEGER, pressure TEXT
                );
                CREATE INDEX IF NOT EXISTS records_date ON records(captured_at, id);
                CREATE TABLE IF NOT EXISTS history_stats (id INTEGER PRIMARY KEY CHECK (id=1), payload_bytes INTEGER NOT NULL);
                INSERT OR IGNORE INTO history_stats VALUES (1, (SELECT COALESCE(SUM(payload_bytes),0) FROM records));
                CREATE TRIGGER IF NOT EXISTS records_insert AFTER INSERT ON records BEGIN
                    UPDATE history_stats SET payload_bytes=payload_bytes+NEW.payload_bytes WHERE id=1;
                END;
                CREATE TRIGGER IF NOT EXISTS records_delete AFTER DELETE ON records BEGIN
                    UPDATE history_stats SET payload_bytes=payload_bytes-OLD.payload_bytes WHERE id=1;
                END;
                PRAGMA user_version=1;
                COMMIT;
                """)
        } catch {
            try? execute("ROLLBACK")
            sqlite3_close(handle); database = nil
            throw error
        }
    }

    private func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    /// Oldest observations are evicted first. Triggers maintain the size across multiple connections.
    private func prune(now: Date) throws {
        try statement("DELETE FROM records WHERE captured_at < ?") {
            sqlite3_bind_double($0, 1, now.timeIntervalSince1970 - retention)
            guard sqlite3_step($0) == SQLITE_DONE else { throw failure("Cannot expire historical data") }
        }
        var bytes = try scalar("SELECT payload_bytes FROM history_stats WHERE id=1")
        while bytes > budget {
            let ids: [Int64] = try statement("SELECT id,payload_bytes FROM records ORDER BY captured_at,id LIMIT 256") { query in
                var ids: [Int64] = [], reclaimed: Int64 = 0
                var status = sqlite3_step(query)
                while status == SQLITE_ROW {
                    ids.append(sqlite3_column_int64(query, 0)); reclaimed += sqlite3_column_int64(query, 1)
                    if reclaimed >= bytes - budget { break }
                    status = sqlite3_step(query)
                }
                guard status == SQLITE_ROW || status == SQLITE_DONE else { throw failure("Cannot prune historical data") }
                return ids
            }
            guard !ids.isEmpty else { throw HistoryStoreError(message: "Historical data size accounting is inconsistent.") }
            try execute("DELETE FROM records WHERE id IN (\(ids.map(String.init).joined(separator: ",")))")
            bytes = try scalar("SELECT payload_bytes FROM history_stats WHERE id=1")
        }
    }

    public func append(_ record: HistoryRecord, now: Date = Date()) throws {
        let json = try encoder.encode(record)
        guard json.count <= maximumRecordBytes else { throw HistoryStoreError(message: "History record exceeds the 2 MiB limit.") }
        let payload = try (json as NSData).compressed(using: .zlib) as Data
        guard Int64(payload.count) <= budget else { throw HistoryStoreError(message: "History record exceeds the storage budget.") }
        try open()
        try transaction {
            // Expire first so the new write can reuse free pages at the physical database limit.
            try prune(now: now)
            try statement("INSERT INTO records(captured_at,kind,payload,payload_bytes,memory_used,memory_compressed,memory_swap,pressure) VALUES (?,?,?,?,?,?,?,?)") { query in
                sqlite3_bind_double(query, 1, record.date.timeIntervalSince1970)
                sqlite3_bind_text(query, 2, record.event == nil ? "sample" : "event", -1, transient)
                let bound = payload.withUnsafeBytes { sqlite3_bind_blob(query, 3, $0.baseAddress, Int32($0.count), transient) }
                guard bound == SQLITE_OK else { throw failure("Cannot bind history record") }
                sqlite3_bind_int64(query, 4, Int64(payload.count))
                if let memory = record.memory {
                    sqlite3_bind_int64(query, 5, Int64(clamping: memory.used))
                    sqlite3_bind_int64(query, 6, Int64(clamping: memory.compressed))
                    if let swap = memory.swapUsed { sqlite3_bind_int64(query, 7, Int64(clamping: swap)) }
                    sqlite3_bind_text(query, 8, memory.pressure.rawValue, -1, transient)
                }
                guard sqlite3_step(query) == SQLITE_DONE else { throw failure("Cannot save historical data") }
            }
            try prune(now: now)
        }
        try execute("PRAGMA incremental_vacuum(64)")
    }

    public func summary(now: Date = Date()) throws -> HistorySummary {
        try open()
        return try transaction {
            try prune(now: now)
            let counts = try statement("SELECT COUNT(*),SUM(kind='sample'),MIN(captured_at),MAX(captured_at) FROM records") { query -> (Int, Int, Date?, Date?) in
                guard sqlite3_step(query) == SQLITE_ROW else { throw failure("Cannot summarize historical data") }
                let count = Int(sqlite3_column_int64(query, 0)), samples = Int(sqlite3_column_int64(query, 1))
                return (count, samples,
                    count == 0 ? nil : Date(timeIntervalSince1970: sqlite3_column_double(query, 2)),
                    count == 0 ? nil : Date(timeIntervalSince1970: sqlite3_column_double(query, 3)))
            }
            let memory = try statement("SELECT AVG(memory_used),MAX(memory_used),MAX(memory_compressed),MAX(memory_swap) FROM records WHERE kind='sample'") { query -> (Double?, UInt64?, UInt64?, UInt64?) in
                guard sqlite3_step(query) == SQLITE_ROW else { throw failure("Cannot summarize memory readings") }
                func bytes(_ column: Int32) -> UInt64? {
                    sqlite3_column_type(query, column) == SQLITE_NULL ? nil : UInt64(sqlite3_column_int64(query, column))
                }
                return (sqlite3_column_type(query, 0) == SQLITE_NULL ? nil : sqlite3_column_double(query, 0), bytes(1), bytes(2), bytes(3))
            }
            let pressure = try statement("SELECT pressure,COUNT(*) FROM records WHERE kind='sample' AND pressure IS NOT NULL GROUP BY pressure") { query in
                var counts: [String: Int] = [:]
                var status = sqlite3_step(query)
                while status == SQLITE_ROW {
                    if let name = sqlite3_column_text(query, 0) { counts[String(cString: name)] = Int(sqlite3_column_int64(query, 1)) }
                    status = sqlite3_step(query)
                }
                guard status == SQLITE_DONE else { throw failure("Cannot summarize memory pressure") }
                return counts
            }
            return HistorySummary(records: counts.0, samples: counts.1, events: counts.0 - counts.1,
                oldest: counts.2, newest: counts.3,
                compressedPayloadBytes: try scalar("SELECT payload_bytes FROM history_stats WHERE id=1"),
                averageUsedBytes: memory.0, peakUsedBytes: memory.1, peakCompressedBytes: memory.2,
                peakSwapBytes: memory.3, pressureSampleCounts: pressure)
        }
    }

    /// Stream one decompressed JSON object per line into an atomic export, without loading history into RAM.
    public func export(to destination: URL, now: Date = Date()) throws {
        let target = destination.resolvingSymlinksInPath().standardizedFileURL
        let source = url.resolvingSymlinksInPath().standardizedFileURL.path
        guard ![source, source + "-wal", source + "-shm"].contains(target.path) else {
            throw HistoryStoreError(message: "Choose an export file outside the history database.")
        }
        try open()
        try transaction { try prune(now: now) }
        let temporary = destination.deletingLastPathComponent().appendingPathComponent(".ramcleaner-export-\(UUID().uuidString)")
        let manager = FileManager.default
        guard manager.createFile(atPath: temporary.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw HistoryStoreError(message: "Cannot create history export at the selected location.")
        }
        defer { try? manager.removeItem(at: temporary) }
        let output = try FileHandle(forWritingTo: temporary)
        defer { try? output.close() }
        try statement("SELECT payload FROM records ORDER BY captured_at,id") { query in
            var status = sqlite3_step(query)
            while status == SQLITE_ROW {
                guard let blob = sqlite3_column_blob(query, 0) else { throw failure("Historical record is missing") }
                let compressed = Data(bytes: blob, count: Int(sqlite3_column_bytes(query, 0)))
                let json = try (compressed as NSData).decompressed(using: .zlib) as Data
                try output.write(contentsOf: json)
                try output.write(contentsOf: Data([10]))
                status = sqlite3_step(query)
            }
            guard status == SQLITE_DONE else { throw failure("Cannot export historical data") }
        }
        try output.synchronize()
        try output.close()
        if manager.fileExists(atPath: destination.path) {
            _ = try manager.replaceItemAt(destination, withItemAt: temporary)
        } else {
            try manager.moveItem(at: temporary, to: destination)
        }
    }

    public func clear() throws {
        try open()
        try transaction { try execute("DELETE FROM records") }
        try execute("PRAGMA incremental_vacuum")
        try checkpoint()
    }

    public func checkpoint() throws {
        guard database != nil else { return }
        try execute("PRAGMA wal_checkpoint(TRUNCATE)")
    }
}
