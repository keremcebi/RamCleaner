import Foundation

public struct HistoryRules: Codable, Sendable {
    public let version: Int
    public let thresholds: AssistantThresholds
    public let enabled: Bool
    public let automaticEnabled: Bool
    public let popupsEnabled: Bool
    public let snoozed: Bool

    public init(thresholds: AssistantThresholds, enabled: Bool, automaticEnabled: Bool, popupsEnabled: Bool, snoozed: Bool = false) {
        version = 2
        self.thresholds = thresholds; self.enabled = enabled
        self.automaticEnabled = automaticEnabled; self.popupsEnabled = popupsEnabled
        self.snoozed = snoozed
    }
}

public struct HistoricalProcess: Codable, Sendable {
    public let identity: ProcessIdentity
    public let parentPID: Int32
    public let category: ProcessCategory
    public let executable: String
    public let residentBytes: UInt64
    public let footprintBytes: UInt64?
    public let cpuNanoseconds: UInt64?
    public let diskReadBytes: UInt64?
    public let diskWrittenBytes: UInt64?
    public let cpuPercent: Double?
    public let idleSeconds: TimeInterval
    public let activityReliable: Bool
    public let activityReason: String
    public let protected: Bool
    public let eligible: Bool
    public let decisionReason: String
    public let cleanupSafetyReason: String?
    public let automationAllowed: Bool
    public let forceAllowed: Bool
    public let listeningPorts: [UInt16]
    public let portsTruncated: Bool
    public let blenderActivity: BlenderActivity?
    public let agentActivity: AgentActivity?

    public init(_ opportunity: OptimizationOpportunity, protectedPIDs: Set<Int32>, grant: Bool?) {
        let entry = opportunity.entry, sample = entry.sample
        identity = opportunity.identity; parentPID = sample.parentPID
        category = entry.category
        // Development display names may contain an AVD argument; never archive it.
        executable = entry.developmentActivity == nil ? entry.title : URL(fileURLWithPath: sample.path).lastPathComponent
        residentBytes = sample.residentBytes; footprintBytes = sample.footprintBytes
        cpuNanoseconds = sample.cpuNanoseconds; diskReadBytes = sample.diskReadBytes
        diskWrittenBytes = sample.diskWrittenBytes; cpuPercent = opportunity.activity.cpuPercent
        idleSeconds = opportunity.activity.idleSeconds; activityReliable = opportunity.activity.reliable
        activityReason = opportunity.activity.reason
        protected = protectedPIDs.contains(entry.id) || !entry.canStop || entry.taskBlocksCleanup
        eligible = opportunity.eligible; decisionReason = opportunity.reason
        cleanupSafetyReason = entry.cleanupSafetyReason; automationAllowed = grant != nil
        forceAllowed = grant == true; listeningPorts = sample.listeningPorts
        portsTruncated = sample.portsTruncated; blenderActivity = entry.blenderActivity
        // A live control capability must never be saved or exported with history.
        agentActivity = entry.agentActivity.map {
            AgentActivity(provider: $0.provider, hostPID: $0.hostPID, chats: $0.chats, connected: $0.connected)
        }
    }
}

public struct HistoricalApp: Codable, Sendable {
    public let pid: Int32
    public let name: String
    public let bundleIdentifier: String?
    public let residentBytes: UInt64
    public let processCount: Int
    public init(_ usage: AppUsage) {
        pid = usage.id; name = usage.app.name; bundleIdentifier = usage.app.bundleIdentifier
        residentBytes = usage.residentBytes; processCount = usage.processCount
    }
}

public struct HistoryEvent: Codable, Sendable {
    public enum Outcome: String, Codable, Sendable {
        case exited, exitedOrIdentityChanged, unconfirmed, canceled, failed
    }
    public enum Kind: String, Codable, Sendable {
        case sessionStarted, sessionEnded, settingsChanged, recommendation
        case manualStopRequested, manualForceRequested, manualQuitFinished
        case automaticStopRequested, automaticForceRequested, automaticExitObserved, automaticExitUnconfirmed
        case actionRejected
    }
    public let kind: Kind
    public let message: String
    public let identity: ProcessIdentity?
    public let actionID: String?
    public let result: Int32?
    public let previousFootprintBytes: UInt64?
    public let outcome: Outcome?
    public init(kind: Kind, message: String, identity: ProcessIdentity? = nil, actionID: String? = nil,
                result: Int32? = nil, previousFootprintBytes: UInt64? = nil, outcome: Outcome? = nil) {
        self.kind = kind; self.message = message; self.identity = identity; self.actionID = actionID
        self.result = result; self.previousFootprintBytes = previousFootprintBytes
        self.outcome = outcome
    }
}

/// A self-contained observation. Missing readings stay missing; old live readings are never substituted.
public struct HistoryRecord: Codable, Sendable {
    /// Version 1 records on Apple Silicon hold CPU time in Mach ticks: multiply their `cpuNanoseconds`
    /// and `cpuPercent` by 125/3. Version 2 holds real nanoseconds and percentages.
    public static let currentSchemaVersion = 2
    public let schemaVersion: Int
    public let sessionID: String
    public let appVersion: String
    public let date: Date
    public let uptime: TimeInterval
    public let memory: MemorySnapshot?
    public let processReadFailed: Bool
    public let readableProcessCount: Int?
    public let foregroundPID: Int32?
    public let foregroundBundleIdentifier: String?
    public let panelVisible: Bool
    public let rules: HistoryRules
    public let apps: [HistoricalApp]
    public let processes: [HistoricalProcess]
    public let event: HistoryEvent?

    public init(sessionID: String, appVersion: String = "0.1.0", date: Date = Date(),
                uptime: TimeInterval = ProcessInfo.processInfo.systemUptime, memory: MemorySnapshot?,
                processReadFailed: Bool = false, readableProcessCount: Int? = nil,
                foregroundPID: Int32? = nil, foregroundBundleIdentifier: String? = nil,
                panelVisible: Bool = false, rules: HistoryRules,
                apps: [HistoricalApp] = [], processes: [HistoricalProcess] = [], event: HistoryEvent? = nil) {
        schemaVersion = Self.currentSchemaVersion; self.sessionID = sessionID; self.appVersion = appVersion
        self.date = date; self.uptime = uptime; self.memory = memory
        self.processReadFailed = processReadFailed; self.readableProcessCount = readableProcessCount
        self.foregroundPID = foregroundPID; self.foregroundBundleIdentifier = foregroundBundleIdentifier
        self.panelVisible = panelVisible; self.rules = rules; self.apps = apps
        self.processes = processes; self.event = event
    }
}

/// Uses uptime for cadence, so changing the clock cannot stop recording.
public struct HistorySamplingPolicy: Sendable {
    private var lastTime: TimeInterval?
    private var lastPressure: MemoryPressure?
    private var lastProcessReadFailed: Bool?
    public init() {}
    public mutating func shouldRecord(now: TimeInterval, pressure: MemoryPressure?, processReadFailed: Bool) -> Bool {
        let due = lastTime.map { now < $0 || now - $0 >= 30 } ?? true
        guard due || pressure != lastPressure || processReadFailed != lastProcessReadFailed else { return false }
        lastTime = now; lastPressure = pressure; lastProcessReadFailed = processReadFailed
        return true
    }
    public mutating func reset() { self = HistorySamplingPolicy() }
}
