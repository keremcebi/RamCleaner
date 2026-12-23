import Foundation

/// Grants and history use the complete identity so a restarted process never inherits permission.
public struct ProcessIdentity: Hashable, Codable, Sendable {
    public let pid: Int32
    public let seconds: UInt64
    public let microseconds: UInt64
    public let path: String
    public init(_ sample: ProcessSample) {
        pid = sample.pid; seconds = sample.startSeconds
        microseconds = sample.startMicroseconds; path = sample.path
    }
}

public struct ProcessActivity: Sendable {
    public let idleSeconds: TimeInterval
    public let cpuPercent: Double?
    public let reliable: Bool
    public let reason: String
    public init(idleSeconds: TimeInterval, cpuPercent: Double?, reliable: Bool, reason: String) {
        self.idleSeconds = idleSeconds
        self.cpuPercent = cpuPercent
        self.reliable = reliable
        self.reason = reason
    }
    public var idleLabel: String {
        guard reliable else { return "Learning idle…" }
        if idleSeconds < 60 { return "Idle ~\(Int(idleSeconds))s" }
        return "Idle ~\(Int(idleSeconds / 60))m"
    }
}

/// Observed inactivity, never time since process launch. Monotonic time excludes wall-clock changes.
public struct ActivityTracker: Sendable {
    private struct Observation: Sendable {
        let sample: ProcessSample
        let time: TimeInterval
        let lastActive: TimeInterval
        let cpuBusySeconds: TimeInterval
        let cpuBusySamples: Int
    }
    private var observations: [ProcessIdentity: Observation] = [:]
    /// When false, only disk writes count as disk activity. Idle processes still read under memory
    /// pressure (page-ins of evicted code, small file polls), which otherwise looks like work.
    public let countsDiskReads: Bool
    public init(countsDiskReads: Bool = true) { self.countsDiskReads = countsDiskReads }
    public mutating func reset() { observations.removeAll() }

    public mutating func update(samples: [ProcessSample], foregroundPIDs: Set<Int32>,
                                now: TimeInterval) -> [Int32: ProcessActivity] {
        let byPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var next: [ProcessIdentity: Observation] = [:]
        var values: [Int32: ProcessActivity] = [:]
        for sample in samples {
            let identity = ProcessIdentity(sample)
            let previous = observations[identity]
            let elapsed = previous.map { now - $0.time } ?? 0
            let counters = sample.cpuNanoseconds != nil && sample.diskReadBytes != nil && sample.diskWrittenBytes != nil
            var reason = "Observing activity"
            var reliable = false
            var cpu: Double?
            var active = true
            var cpuBusySeconds: TimeInterval = 0
            var cpuBusySamples = 0
            if let previous, elapsed > 0, elapsed <= 30, counters,
               let currentCPU = sample.cpuNanoseconds, let oldCPU = previous.sample.cpuNanoseconds,
               let read = sample.diskReadBytes, let oldRead = previous.sample.diskReadBytes,
               let written = sample.diskWrittenBytes, let oldWritten = previous.sample.diskWrittenBytes,
               currentCPU >= oldCPU, read >= oldRead, written >= oldWritten {
                cpu = Double(currentCPU - oldCPU) / (elapsed * 1_000_000_000) * 100
                let oldMemory = previous.sample.footprintBytes ?? previous.sample.residentBytes
                let memory = sample.footprintBytes ?? sample.residentBytes
                let growth = memory > oldMemory ? memory - oldMemory : 0
                reliable = true
                // Measured over 30 s windows, idle helpers and finished AI chats stay below 1% of a core
                // at least 97% of the time, so 1% separates idle from working.
                let backgroundActivity = cpu! >= 1 || read != oldRead || written != oldWritten || growth > 1_048_576
                if cpu! >= 1 {
                    cpuBusySeconds = previous.cpuBusySeconds + elapsed
                    cpuBusySamples = min(2, previous.cpuBusySamples + 1)
                }
                // Rates keep the tolerances consistent with both the 3s and 10s scan intervals.
                let readBytes = countsDiskReads ? Double(read - oldRead) : 0
                let diskBytesPerSecond = (readBytes + Double(written - oldWritten)) / elapsed
                let sustainedCPU = cpuBusySamples >= 2 && cpuBusySeconds >= 10
                let significantDisk = diskBytesPerSecond >= 65_536
                let significantGrowth = Double(growth) > max(4_194_304, elapsed * 1_048_576)
                active = sustainedCPU || significantDisk || significantGrowth
                if sustainedCPU { reason = "Sustained CPU activity" }
                else if significantDisk { reason = "Disk activity at or above 64 KiB/s" }
                else if significantGrowth { reason = "Significant memory growth" }
                else { reason = backgroundActivity ? "Minor background activity tolerated" : "Low CPU; no observed disk activity" }
            }
            if foregroundPIDs.contains(sample.pid) {
                active = true; reason = "App in use"
            }
            let lastActive = active ? now : (previous?.lastActive ?? now)
            next[identity] = Observation(sample: sample, time: now, lastActive: lastActive,
                                         cpuBusySeconds: cpuBusySeconds, cpuBusySamples: cpuBusySamples)
            values[sample.pid] = ProcessActivity(idleSeconds: max(0, now - lastActive), cpuPercent: cpu,
                                                reliable: reliable, reason: reason)
        }
        // A busy/unknown descendant keeps its ancestors active, even across category boundaries.
        for sample in samples {
            guard let activity = values[sample.pid] else { continue }
            var parent = sample.parentPID
            var visited: Set<Int32> = [sample.pid]
            while let ancestor = byPID[parent], visited.insert(parent).inserted {
                if let old = values[parent], !activity.reliable || activity.idleSeconds < old.idleSeconds {
                    values[parent] = ProcessActivity(idleSeconds: activity.reliable ? min(old.idleSeconds, activity.idleSeconds) : 0,
                        cpuPercent: old.cpuPercent, reliable: old.reliable && activity.reliable,
                        reason: "Recent or unknown descendant activity")
                }
                parent = ancestor.parentPID
            }
        }
        // Preserve propagated last-activity times for the next scan.
        for sample in samples {
            let key = ProcessIdentity(sample)
            if let old = next[key], let activity = values[sample.pid] {
                next[key] = Observation(sample: sample, time: now, lastActive: now - activity.idleSeconds,
                                        cpuBusySeconds: old.cpuBusySeconds, cpuBusySamples: old.cpuBusySamples)
            }
        }
        observations = next // Prunes exited identities and bounds memory to current processes.
        return values
    }
}

public struct AssistantThresholds: Codable, Sendable {
    public var idleMinutes: Double
    public var memoryMiB: Double
    public var score: Double
    public init(idleMinutes: Double = 5, memoryMiB: Double = 100, score: Double = 500) {
        self.idleMinutes = idleMinutes.isFinite ? min(1440, max(1, idleMinutes)) : 5
        self.memoryMiB = memoryMiB.isFinite ? min(131072, max(16, memoryMiB)) : 100
        self.score = score.isFinite ? min(1_000_000_000, max(16, score)) : 500
    }
}

public struct OptimizationOpportunity: Identifiable, Sendable {
    public var id: Int32 { entry.id }
    public let entry: ProcessEntry
    public let activity: ProcessActivity
    public let score: Double
    public let cleanupAllowed: Bool
    public let eligible: Bool
    public let reason: String
    public var identity: ProcessIdentity { ProcessIdentity(entry.sample) }
    public var meetsDisplayThresholds: Bool { eligible }
}

public enum AssistantRanking {
    public static func rank(entries: [ProcessEntry], activity: [Int32: ProcessActivity],
                            protectedPIDs: Set<Int32>, thresholds: AssistantThresholds) -> [OptimizationOpportunity] {
        entries.map { entry in
            let observed = activity[entry.id] ?? ProcessActivity(idleSeconds: 0, cpuPercent: nil,
                                                               reliable: false, reason: "Observing activity")
            let mib = Double(entry.memoryBytes) / 1_048_576
            let score = observed.idleSeconds / 60 * mib
            let protected = protectedPIDs.contains(entry.id) || !entry.canStop || entry.taskBlocksCleanup || entry.category == .webkit
            let quietCPU = observed.cpuPercent.map { $0.isFinite && $0 >= 0 && $0 < 1 } ?? false
            let nativeCheckAvailable = entry.sample.footprintBytes != nil && entry.sample.cpuNanoseconds != nil &&
                entry.sample.diskReadBytes != nil && entry.sample.diskWrittenBytes != nil
            let cleanupAllowed = entry.cleanupSafetyReason != nil && !protected && observed.reliable && quietCPU && nativeCheckAvailable
            let reason: String
            if entry.developmentActivity?.blocksCleanup == true { reason = entry.developmentActivity!.explanation }
            else if entry.taskBlocksCleanup { reason = "Blender: \(entry.blenderActivity?.label ?? "Task status unknown") · automatic cleanup blocked" }
            else if protected { reason = "Protected / app in use" }
            else if entry.cleanupSafetyReason == nil { reason = "Cannot establish that this workload is safe to stop" }
            else if !observed.reliable { reason = "Learning activity" }
            else if !nativeCheckAvailable { reason = "Activity counters unavailable for final cleanup check" }
            else if !quietCPU { reason = "Current CPU activity is not quiet" }
            else if observed.idleSeconds < thresholds.idleMinutes * 60 { reason = "Below idle threshold" }
            else if mib < thresholds.memoryMiB { reason = "Below memory threshold" }
            else if score < thresholds.score { reason = "Below score threshold" }
            else { reason = entry.cleanupSafetyReason! }
            return OptimizationOpportunity(entry: entry, activity: observed, score: score, cleanupAllowed: cleanupAllowed,
                eligible: cleanupAllowed && observed.idleSeconds >= thresholds.idleMinutes * 60 &&
                    mib >= thresholds.memoryMiB && score >= thresholds.score,
                reason: reason)
        }.sorted {
            if $0.score != $1.score { return $0.score > $1.score }
            if $0.entry.memoryBytes != $1.entry.memoryBytes { return $0.entry.memoryBytes > $1.entry.memoryBytes }
            return $0.id < $1.id
        }
    }
}

public struct AutomationRequest: Sendable {
    public let opportunity: OptimizationOpportunity
    public let force: Bool
    public let canEscalate: Bool
}

/// Side-effect-free decisions. Actual signals remain in the native identity/activity-checked boundary.
public struct AutomationPlanner: Sendable {
    private struct Attempt: Sendable { let time: TimeInterval; let canEscalate: Bool; var finished: Bool }
    private var attempts: [ProcessIdentity: Attempt] = [:]
    private var lastAction: TimeInterval = -.infinity
    public init() {}
    public mutating func reset() { attempts.removeAll(); lastAction = -.infinity }
    public mutating func next(opportunities: [OptimizationOpportunity], grants: [ProcessIdentity: Bool],
                              pressure: MemoryPressure, enabled: Bool, now: TimeInterval) -> AutomationRequest? {
        let live = Set(opportunities.map(\.identity))
        attempts = attempts.filter { live.contains($0.key) }
        for opportunity in opportunities {
            if !enabled || !opportunity.eligible || grants[opportunity.identity] == nil {
                attempts[opportunity.identity]?.finished = true
            }
        }
        guard enabled, pressure == .warning || pressure == .critical else { return nil }
        // Force escalation is separately allowed and uses a fresh eligible observation after 20 seconds.
        for opportunity in opportunities where opportunity.eligible {
            if let attempted = attempts[opportunity.identity], !attempted.finished, attempted.canEscalate,
               now - attempted.time >= 20, now - attempted.time <= 60,
               grants[opportunity.identity] == true {
                return AutomationRequest(opportunity: opportunity, force: true, canEscalate: true)
            }
        }
        guard now - lastAction >= 60 else { return nil }
        guard let candidate = opportunities.first(where: {
            $0.eligible && grants[$0.identity] != nil && attempts[$0.identity] == nil
        }) else { return nil }
        return AutomationRequest(opportunity: candidate, force: false, canEscalate: grants[candidate.identity] == true)
    }
    public mutating func record(_ request: AutomationRequest, now: TimeInterval) {
        if request.force { attempts[request.opportunity.identity]?.finished = true }
        else { attempts[request.opportunity.identity] = Attempt(time: now, canEscalate: request.canEscalate, finished: false) }
        lastAction = now
    }
}

public struct RecommendationPlanner: Sendable {
    public private(set) var snoozeUntil: TimeInterval = 0
    private var lastPopup: TimeInterval = -.infinity
    private var dismissed: [ProcessIdentity: TimeInterval] = [:]
    public init() {}
    public mutating func snooze(now: TimeInterval) { snoozeUntil = now + 15 * 60 }
    public mutating func next(opportunities: [OptimizationOpportunity], grants: [ProcessIdentity: Bool],
                              pressure: MemoryPressure, enabled: Bool, popups: Bool, automatic: Bool,
                              panelVisible: Bool, now: TimeInterval) -> OptimizationOpportunity? {
        let live = Set(opportunities.map(\.identity))
        dismissed = dismissed.filter { live.contains($0.key) }
        guard enabled, popups, !panelVisible, pressure == .warning || pressure == .critical,
              now >= snoozeUntil, now - lastPopup >= 5 * 60 else { return nil }
        guard let opportunity = opportunities.first(where: {
            $0.eligible && (grants[$0.identity] == nil || !automatic) &&
                now - (dismissed[$0.identity] ?? -.infinity) >= 30 * 60
        }) else { return nil }
        lastPopup = now
        dismissed[opportunity.identity] = now
        return opportunity
    }
}
