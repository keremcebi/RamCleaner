import Foundation
import Darwin

public enum BlenderTask: String, Codable, Sendable {
    case baking, rendering, previewing, ready, unknown, unavailable
    case fluidBaking, clothBaking, simulationBaking, geometryNodesBaking
}

/// Ready means no supported job was observed, not that every Blender operation is finished.
public struct BlenderActivity: Codable, Sendable {
    public let task: BlenderTask
    public let unsavedChanges: Bool
    public init(task: BlenderTask, unsavedChanges: Bool = false) {
        self.task = task; self.unsavedChanges = unsavedChanges
    }
    public var blocksCleanup: Bool { task != .ready || unsavedChanges }
    public var label: String {
        switch task {
        case .baking: return "Baking"
        case .fluidBaking: return "Baking fluid"
        case .clothBaking: return "Baking cloth"
        case .simulationBaking: return "Baking simulation"
        case .geometryNodesBaking: return "Baking Geometry Nodes"
        case .rendering: return "Rendering"
        case .previewing: return "Rendering preview"
        case .ready: return unsavedChanges ? "Unsaved changes" : "No reported job"
        case .unknown: return "Task status unknown"
        case .unavailable: return "Add-on disconnected"
        }
    }
}

public enum BlenderActivityBridge {
    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/RamCleaner/Blender", isDirectory: true)
    }
    public static let maximumAge: TimeInterval = 15
    public static let protocolVersion = 2

    private struct Report: Decodable {
        let version: Int
        let pid: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
        let path: String
        let uptime: TimeInterval
        let task: BlenderTask
        let unsavedChanges: Bool
    }

    /// Missing, invalid, stale or recycled-PID reports never authorize cleanup.
    public static func read(_ sample: ProcessSample, directory: URL = directory,
                            now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> BlenderActivity {
        let unavailable = BlenderActivity(task: .unavailable)
        let url = directory.appendingPathComponent("\(sample.pid).json")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return unavailable }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_mode & 0o077 == 0,
              metadata.st_size > 0, metadata.st_size <= 16_384 else { return unavailable }
        var data = Data(count: Int(metadata.st_size))
        let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard count == data.count, let report = try? JSONDecoder().decode(Report.self, from: data),
              report.version == protocolVersion, report.pid == sample.pid,
              report.startSeconds == sample.startSeconds, report.startMicroseconds == sample.startMicroseconds,
              sample.startSeconds > 0, report.path == sample.path,
              report.uptime.isFinite, report.uptime >= 0,
              now >= report.uptime, now - report.uptime <= maximumAge,
              report.task != .unavailable else { return unavailable }
        return BlenderActivity(task: report.task, unsavedChanges: report.unsavedChanges)
    }

    private static func root(for entry: ProcessEntry, byPID: [Int32: ProcessEntry]) -> ProcessEntry? {
        var cursor = entry
        var candidate: ProcessEntry?
        var visited: Set<Int32> = []
        while visited.insert(cursor.id).inserted {
            if cursor.category == .blender {
                candidate = cursor
                if cursor.sample.path.split(separator: "/").last?.lowercased() == "blender" { return cursor }
            }
            guard let parent = byPID[cursor.sample.parentPID] else { break }
            cursor = parent
        }
        return candidate
    }

    /// Descendants share Blender's status even when classified as a different application.
    public static func applying(to entries: [ProcessEntry], directory: URL = directory,
                                now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [ProcessEntry] {
        let byPID = Dictionary(entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var reports: [Int32: BlenderActivity] = [:]
        return entries.map { entry in
            guard let root = root(for: entry, byPID: byPID) else { return entry }
            let status = reports[root.id] ?? read(root.sample, directory: directory, now: now)
            reports[root.id] = status
            return ProcessEntry(sample: entry.sample, category: entry.category, title: entry.title,
                                context: entry.context, canStop: entry.canStop, blenderActivity: status,
                                agentActivity: entry.agentActivity, developmentActivity: entry.developmentActivity)
        }
    }

    /// Re-read the reporter at the signal boundary; the sampled label can be several seconds old.
    public static func allowsAutomaticCleanup(_ entry: ProcessEntry, entries: [ProcessEntry],
                                              directory: URL = directory,
                                              now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard entry.category == .blender || entry.blenderActivity != nil else { return true }
        return applying(to: entries, directory: directory, now: now)
            .first { $0.id == entry.id }?.blenderActivity?.blocksCleanup == false
    }
}
