import Foundation
import Darwin

public enum AgentProvider: String, Codable, Sendable { case codex, claude }

public enum AgentChatState: String, Codable, Sendable {
    case working, waitingForApproval, waitingForInput, finished, unknown

    public var label: String {
        switch self {
        case .working: return "Working"
        case .waitingForApproval: return "Waiting for approval"
        case .waitingForInput: return "Waiting for input"
        case .finished: return "Finished"
        case .unknown: return "Chat state unknown"
        }
    }
}

public struct AgentChat: Codable, Sendable {
    public let id: String
    public let state: AgentChatState
    public let stateSinceUptime: TimeInterval
    public let canStop: Bool?

    public init(id: String, state: AgentChatState, stateSinceUptime: TimeInterval, canStop: Bool? = nil) {
        self.id = id; self.state = state; self.stateSinceUptime = stateSinceUptime; self.canStop = canStop
    }

    public func idleSeconds(now: TimeInterval) -> TimeInterval? {
        guard state == .finished, now >= stateSinceUptime else { return nil }
        return now - stateSinceUptime
    }
}

/// A Stop capability targets one session through its private bridge, never a shared host PID.
public struct AgentActivity: Codable, Sendable {
    public let provider: AgentProvider
    public let hostPID: Int32
    public let chats: [AgentChat]
    public let connected: Bool
    public let controlToken: String?

    public init(provider: AgentProvider, hostPID: Int32, chats: [AgentChat], connected: Bool,
                controlToken: String? = nil) {
        self.provider = provider; self.hostPID = hostPID; self.chats = chats
        self.connected = connected; self.controlToken = controlToken
    }

    public func canStop(_ chat: AgentChat) -> Bool {
        connected && controlToken != nil && chat.canStop == true && chat.state != .unknown
    }

    /// A Claude worker serves exactly one chat, so ending the worker stops only that chat,
    /// even when the bridge has lost track of the chat's state.
    public func canStopUnknownClaudeChat(_ chat: AgentChat) -> Bool {
        provider == .claude && connected && chats.count == 1 && chats[0].id == chat.id && chat.state == .unknown
    }

    public var label: String {
        guard connected, !chats.isEmpty else { return "Chat state unknown" }
        if chats.count == 1 { return chats[0].state.label }
        let working = chats.filter { $0.state == .working }.count
        let finished = chats.filter { $0.state == .finished }.count
        return "\(chats.count) chats · \(working) working · \(finished) finished"
    }
}

public enum AgentActivityBridge {
    public static var directory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/RamCleaner/Agents", isDirectory: true)
    }
    public static let maximumAge: TimeInterval = 15

    private struct Report: Decodable {
        let version: Int
        let pid: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
        let path: String
        let uptime: TimeInterval
        let provider: AgentProvider
        let chats: [AgentChat]
        let controlToken: String?
    }

    public static func provider(for sample: ProcessSample) -> AgentProvider? {
        let path = sample.path.lowercased()
        let name = path.split(separator: "/").last.map(String.init) ?? sample.name.lowercased()
        if name == "codex" { return .codex }
        if name == "claude" { return .claude }
        return nil
    }

    public static func read(_ sample: ProcessSample, directory: URL = directory,
                            now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> AgentActivity? {
        guard let provider = provider(for: sample) else { return nil }
        let unknown = AgentActivity(provider: provider, hostPID: sample.pid, chats: [], connected: false)
        let fd = open(directory.appendingPathComponent("\(sample.pid).json").path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return unknown }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_mode & 0o077 == 0,
              metadata.st_size > 0, metadata.st_size <= 262_144 else { return unknown }
        var data = Data(count: Int(metadata.st_size))
        let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard count == data.count, let report = try? JSONDecoder().decode(Report.self, from: data),
              report.version == 1, report.pid == sample.pid, report.provider == provider,
              report.startSeconds == sample.startSeconds, report.startMicroseconds == sample.startMicroseconds,
              sample.startSeconds > 0, report.path == sample.path,
              report.uptime.isFinite, report.uptime >= 0, now >= report.uptime,
              now - report.uptime <= maximumAge, report.chats.count <= 512,
              Set(report.chats.map(\.id)).count == report.chats.count,
              report.chats.allSatisfy({ !$0.id.isEmpty && $0.id.utf8.count <= 128 &&
                  $0.id.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "_-".contains($0)) } &&
                  $0.stateSinceUptime.isFinite && $0.stateSinceUptime >= 0 && $0.stateSinceUptime <= report.uptime }) else {
            return unknown
        }
        let token = report.controlToken.flatMap { value -> String? in
            value.count == 32 && value.allSatisfy { $0.isASCII && $0.isHexDigit } ? value : nil
        }
        return AgentActivity(provider: provider, hostPID: sample.pid, chats: report.chats, connected: true,
                             controlToken: token)
    }

    public static func applying(to entries: [ProcessEntry], samples: [ProcessSample], directory: URL = directory,
                                now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [ProcessEntry] {
        let byPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var reports: [Int32: AgentActivity] = [:]
        return entries.map { entry in
            var cursor = entry.sample
            var visited: Set<Int32> = []
            var activity: AgentActivity?
            while visited.insert(cursor.pid).inserted {
                if provider(for: cursor) != nil {
                    activity = reports[cursor.pid] ?? read(cursor, directory: directory, now: now)
                    reports[cursor.pid] = activity
                    break
                }
                guard let parent = byPID[cursor.parentPID] else { break }
                cursor = parent
            }
            return ProcessEntry(sample: entry.sample, category: entry.category, title: entry.title,
                context: entry.context, canStop: entry.canStop, blenderActivity: entry.blenderActivity,
                agentActivity: activity, developmentActivity: entry.developmentActivity)
        }
    }
}

public enum AgentForegroundPolicy {
    /// Foreground ownership still protects every child from signals. It does not prove
    /// that a separate agent worker or any of its chats received user input.
    public static func activityPIDs(samples: [ProcessSample], protectedPIDs: Set<Int32>) -> Set<Int32> {
        let byPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        return Set(protectedPIDs.filter { pid in
            var cursor = byPID[pid]
            var visited: Set<Int32> = []
            while let sample = cursor, visited.insert(sample.pid).inserted {
                if AgentActivityBridge.provider(for: sample) != nil { return false }
                cursor = byPID[sample.parentPID]
            }
            return true
        })
    }
}

public struct AgentHostSummary: Sendable {
    public let sample: ProcessSample
    public let activity: AgentActivity
    public let footprintBytes: UInt64
    public let processCount: Int
    /// The worker and its descendants.
    public let memberPIDs: [Int32]

    public init(sample: ProcessSample, activity: AgentActivity, footprintBytes: UInt64, processCount: Int,
                memberPIDs: [Int32] = []) {
        self.sample = sample; self.activity = activity; self.footprintBytes = footprintBytes
        self.processCount = processCount; self.memberPIDs = memberPIDs
    }

    /// How long every process of this host has been quiet; nil until all of them have reliable observations.
    public func quietSeconds(processActivity: [Int32: ProcessActivity]) -> TimeInterval? {
        var quiet = TimeInterval.infinity
        for pid in memberPIDs.isEmpty ? [sample.pid] : memberPIDs {
            guard let observed = processActivity[pid], observed.reliable else { return nil }
            quiet = min(quiet, observed.idleSeconds)
        }
        return quiet
    }

    /// Claude chats in an unknown state whose processes have been quiet for at least `minimumQuietSeconds`.
    public func stoppableUnknownChats(processActivity: [Int32: ProcessActivity],
                                      minimumQuietSeconds: TimeInterval) -> [AgentChat] {
        guard let quiet = quietSeconds(processActivity: processActivity), quiet >= minimumQuietSeconds else { return [] }
        return activity.chats.filter { activity.canStopUnknownClaudeChat($0) }
    }

    public func reviewableChats(now: TimeInterval) -> [AgentChat] {
        activity.chats.filter { ($0.idleSeconds(now: now) ?? 0) >= 120 }
    }

    /// Finished chats idle for at least `minimumIdleSeconds` that the bridge can stop individually.
    public func stoppableIdleChats(minimumIdleSeconds: TimeInterval, now: TimeInterval) -> [AgentChat] {
        activity.chats.filter { chat in
            guard let idle = chat.idleSeconds(now: now) else { return false }
            return idle >= minimumIdleSeconds && activity.canStop(chat)
        }
    }

    public static func group(entries: [ProcessEntry], now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [AgentHostSummary] {
        let roots = entries.filter { $0.agentActivity?.hostPID == $0.id }
        return roots.compactMap { root in
            guard let activity = root.agentActivity else { return nil }
            let members = entries.filter { $0.agentActivity?.hostPID == root.id }
            let bytes = members.reduce(UInt64(0)) { partial, entry in
                let (sum, overflow) = partial.addingReportingOverflow(entry.memoryBytes)
                return overflow ? .max : sum
            }
            return AgentHostSummary(sample: root.sample, activity: activity,
                footprintBytes: bytes, processCount: members.count, memberPIDs: members.map(\.id))
        }.sorted {
            let left = !$0.reviewableChats(now: now).isEmpty
            let right = !$1.reviewableChats(now: now).isEmpty
            if left != right { return left }
            if $0.footprintBytes != $1.footprintBytes { return $0.footprintBytes > $1.footprintBytes }
            return $0.sample.pid < $1.sample.pid
        }
    }
}
