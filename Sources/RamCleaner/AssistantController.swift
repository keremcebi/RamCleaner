import AppKit
import RamCleanerCore
import Darwin

@MainActor
final class AssistantState {
    var enabled: Bool
    var popupsEnabled: Bool
    var automaticEnabled: Bool
    var thresholds: AssistantThresholds
    private(set) var activity: [Int32: ProcessActivity] = [:]
    private(set) var opportunities: [OptimizationOpportunity] = []
    private(set) var grants: [ProcessIdentity: Bool] = [:] // false = Stop only; true = force escalation too.
    private(set) var protectedPIDs: Set<Int32> = []
    private(set) var recentActions: [String] = []
    private var recommendations = RecommendationPlanner()
    var snoozeUntil: TimeInterval { recommendations.snoozeUntil }
    private var tracker = ActivityTracker()
    /// Chat processes only, measured by their own CPU and disk activity. Unlike `activity`, an unknown
    /// chat state does not count as busy here, so a quiet chat whose state the bridge lost can be stopped.
    /// Disk reads are ignored: idle Claude workers page their large binary back in under memory pressure,
    /// so reads would keep every chat "active". Real chat work writes its transcript.
    private var agentQuietTracker = ActivityTracker(countsDiskReads: false)
    private(set) var agentQuietActivity: [Int32: ProcessActivity] = [:]
    private var developmentIdleTracker = DevelopmentIdleTracker()
    private var awaitingExit: [ProcessIdentity: (bytes: UInt64, time: TimeInterval, actionID: String)] = [:]
    var planner = AutomationPlanner()
    var onRecommendation: ((OptimizationOpportunity) -> Void)?
    var onHistoryEvent: ((HistoryEvent) -> Void)?
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let initial = AssistantThresholds()
        defaults.register(defaults: ["assistantEnabled": true, "assistantPopups": true,
                                    "assistantAutomatic": false, "assistantIdleMinutes": initial.idleMinutes,
                                    "assistantMemoryMiB": initial.memoryMiB, "assistantScore": initial.score])
        enabled = defaults.bool(forKey: "assistantEnabled")
        popupsEnabled = defaults.bool(forKey: "assistantPopups")
        automaticEnabled = defaults.bool(forKey: "assistantAutomatic")
        thresholds = AssistantThresholds(idleMinutes: defaults.double(forKey: "assistantIdleMinutes"),
                                         memoryMiB: defaults.double(forKey: "assistantMemoryMiB"),
                                         score: defaults.double(forKey: "assistantScore"))
    }

    func saveSettings() {
        defaults.set(enabled, forKey: "assistantEnabled")
        defaults.set(popupsEnabled, forKey: "assistantPopups")
        defaults.set(automaticEnabled, forKey: "assistantAutomatic")
        defaults.set(thresholds.idleMinutes, forKey: "assistantIdleMinutes")
        defaults.set(thresholds.memoryMiB, forKey: "assistantMemoryMiB")
        defaults.set(thresholds.score, forKey: "assistantScore")
    }

    func allow(_ entry: ProcessEntry, force: Bool) {
        guard entry.cleanupSafetyReason != nil else { return }
        grants[ProcessIdentity(entry.sample)] = force
        automaticEnabled = true
        saveSettings()
    }
    func revoke(_ entry: ProcessEntry) { grants.removeValue(forKey: ProcessIdentity(entry.sample)) }
    func revokeAll() { grants.removeAll(); automaticEnabled = false; saveSettings() }
    func recordAction(_ message: String, event: HistoryEvent? = nil) {
        recentActions.insert(message, at: 0)
        if recentActions.count > 10 { recentActions.removeLast(recentActions.count - 10) }
        if let event { onHistoryEvent?(event) }
    }
    func pendingActionID(for sample: ProcessSample) -> String? { awaitingExit[ProcessIdentity(sample)]?.actionID }
    func expectExit(_ sample: ProcessSample, actionID: String) {
        awaitingExit[ProcessIdentity(sample)] = (sample.footprintBytes ?? sample.residentBytes,
                                                 ProcessInfo.processInfo.systemUptime, actionID)
    }
    func snooze() { recommendations.snooze(now: ProcessInfo.processInfo.systemUptime) }

    static func familyPIDs(samples: [ProcessSample], groups: [AppUsage], foreground: Int32?, ownPID: Int32) -> Set<Int32> {
        var roots: Set<Int32> = [ownPID]
        if let foreground { roots.insert(foreground) }
        for group in groups where group.id == foreground || group.app.bundleIdentifier == "com.apple.finder" {
            roots.formUnion(group.processIDs)
        }
        // Protect descendants even when an app bundle is not available.
        let parents = Dictionary(samples.map { ($0.pid, $0.parentPID) }, uniquingKeysWith: { first, _ in first })
        var protected = roots
        for sample in samples {
            var ancestor = sample.pid
            var visited: Set<Int32> = []
            while visited.insert(ancestor).inserted {
                if roots.contains(ancestor) { protected.insert(sample.pid); break }
                guard let parent = parents[ancestor], parent > 1 else { break }
                ancestor = parent
            }
        }
        return protected
    }

    func observe(samples: [ProcessSample], entries: [ProcessEntry], groups: [AppUsage], foreground: Int32?,
                 now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        let observed = Dictionary(samples.map { ($0.pid, ProcessIdentity($0)) }, uniquingKeysWith: { first, _ in first })
        for (identity, previous) in awaitingExit {
            if (observed[identity.pid] != nil && observed[identity.pid] != identity) ||
                (kill(identity.pid, 0) != 0 && errno == ESRCH) {
                let message = "PID \(identity.pid) exited or changed. Previous footprint: \(MemoryFormatting.bytes(previous.bytes)); actual system savings may differ."
                recordAction(message, event: HistoryEvent(kind: .automaticExitObserved, message: message,
                    identity: identity, actionID: previous.actionID, previousFootprintBytes: previous.bytes, outcome: .exitedOrIdentityChanged))
                awaitingExit.removeValue(forKey: identity)
            } else if now - previous.time > 60 {
                let message = "PID \(identity.pid) has not confirmed exit after 60 seconds."
                recordAction(message, event: HistoryEvent(kind: .automaticExitUnconfirmed, message: message,
                    identity: identity, actionID: previous.actionID, outcome: .unconfirmed))
                awaitingExit.removeValue(forKey: identity)
            }
        }
        protectedPIDs = Self.familyPIDs(samples: samples, groups: groups, foreground: foreground,
                                        ownPID: ProcessInfo.processInfo.processIdentifier)
        // Reported work resets observed idle even when Blender is waiting on a GPU.
        let activeTasks = Set(entries.filter(\.taskBlocksCleanup).map(\.id))
        let resumedBuilds = developmentIdleTracker.update(entries: entries)
        let foregroundActivity = AgentForegroundPolicy.activityPIDs(samples: samples, protectedPIDs: protectedPIDs)
        let busyAgents = Set(entries.filter { entry in
            guard let report = entry.agentActivity, report.connected else { return false }
            return report.chats.isEmpty || report.chats.contains { $0.state != .finished }
        }.map(\.id))
        let agentPIDs = Set(entries.filter { $0.agentActivity != nil }.map(\.id))
        agentQuietActivity = agentQuietTracker.update(samples: samples.filter { agentPIDs.contains($0.pid) },
            foregroundPIDs: foregroundActivity.union(activeTasks), now: now)
        activity = tracker.update(samples: samples,
            foregroundPIDs: foregroundActivity.union(activeTasks).union(busyAgents).union(resumedBuilds), now: now)
        // Shared WebKit has uncertain ownership and is excluded from cleanup.
        protectedPIDs.formUnion(entries.filter { $0.category == .webkit }.map(\.id))
        let live = Set(entries.map { ProcessIdentity($0.sample) })
        grants = grants.filter { live.contains($0.key) }
        rerank(entries: entries)
    }

    func rerank(entries: [ProcessEntry]) {
        opportunities = AssistantRanking.rank(entries: entries, activity: activity,
                                               protectedPIDs: protectedPIDs, thresholds: thresholds)
    }

    func recommendation(now: TimeInterval, pressure: MemoryPressure, panelVisible: Bool) -> OptimizationOpportunity? {
        recommendations.next(opportunities: opportunities, grants: grants, pressure: pressure,
                             enabled: enabled, popups: popupsEnabled, automatic: automaticEnabled,
                             panelVisible: panelVisible, now: now)
    }

    var summary: String {
        guard enabled else { return "Assistant paused · monitoring continues" }
        if ProcessInfo.processInfo.systemUptime < snoozeUntil { return "Assistant snoozed for up to 15 minutes" }
        let eligible = opportunities.filter(\.eligible).count
        let mode = automaticEnabled ? "\(grants.count) allowed" : "recommend first"
        return "\(eligible) opportunities · \(mode)"
    }
}

extension MemoryMonitor {
    func runAssistant() {
        guard !diagnosticMode, !historyStopping, NSApp.modalWindow == nil, let pressure = snapshot?.pressure,
              error == nil, !processReadFailed else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let active = assistant.enabled && assistant.automaticEnabled && now >= assistant.snoozeUntil
        if let request = assistant.planner.next(opportunities: assistant.opportunities, grants: assistant.grants,
                                                pressure: pressure, enabled: active, now: now) {
            let entry = request.opportunity.entry
            guard !isQuitting(entry.sample) else { return }
            // Refresh foreground ownership at action time; native code also rechecks identity and activity.
            let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
            let current = Self.runningApps()
            let currentGroup = current.first { $0.pid == foreground }
            let isForegroundHelper = currentGroup.map {
                !($0.bundlePath.isEmpty) && (entry.sample.path == $0.bundlePath ||
                    entry.sample.path.hasPrefix($0.bundlePath + "/"))
            } ?? false
            guard !assistant.protectedPIDs.contains(entry.id), entry.id != foreground,
                  !isForegroundHelper, protectionReason(for: entry) == nil else { return }
            guard BlenderActivityBridge.allowsAutomaticCleanup(entry, entries: processes) else { return }
            let actionID = assistant.pendingActionID(for: entry.sample) ?? UUID().uuidString
            let result = DevelopmentProcessBridge.requestIdleStop(entry, force: request.force)
            if result == 0 {
                assistant.planner.record(request, now: now)
                assistant.expectExit(entry.sample, actionID: actionID)
                let message = "\(request.force ? "Auto force stop" : "Auto stop") sent to \(entry.category.rawValue) PID \(entry.id). Memory release is not yet confirmed."
                assistant.recordAction(message, event: HistoryEvent(
                    kind: request.force ? .automaticForceRequested : .automaticStopRequested,
                    message: message, identity: request.opportunity.identity, actionID: actionID, result: result,
                    previousFootprintBytes: entry.memoryBytes))
                actionMessage = message
            } else {
                let message = "Automation rejected for PID \(entry.id): \(String(cString: strerror(result)))."
                recordHistoryEvent(HistoryEvent(kind: .actionRejected, message: message,
                    identity: request.opportunity.identity, actionID: actionID, result: result))
                if result != EBUSY {
                    assistant.revoke(entry)
                    assistant.recordAction(message)
                }
            }
        }
        if let opportunity = assistant.recommendation(now: now, pressure: pressure, panelVisible: isVisible) {
            recordHistoryEvent(HistoryEvent(kind: .recommendation, message: opportunity.reason, identity: opportunity.identity))
            assistant.onRecommendation?(opportunity)
        }
    }

    func updateAssistantSettings() {
        assistant.saveSettings()
        assistant.rerank(entries: processes)
        recordHistoryEvent(HistoryEvent(kind: .settingsChanged, message: "Optimization settings or permissions updated."))
        onUpdate?()
    }
}

extension AssistantState {
    /// Uses synthetic identities and isolated preferences; it never invokes the signal boundary.
    static func validateBehavior() -> Bool {
        let suite = "dev.ramcleaner.assistant-smoke.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { return false }
        defer { defaults.removePersistentDomain(forName: suite) }
        let state = AssistantState(defaults: defaults)
        guard state.enabled, state.popupsEnabled, !state.automaticEnabled, state.grants.isEmpty else { return false }
        func samples(start: UInt64 = 100) -> [ProcessSample] {
            [ProcessSample(pid: 10, parentPID: 1, residentBytes: 300 * 1_048_576, name: "Code",
                path: "/Applications/Visual Studio Code.app/Contents/MacOS/Code", startSeconds: 100,
                footprintBytes: 300 * 1_048_576, cpuNanoseconds: 0, diskReadBytes: 0, diskWrittenBytes: 0),
             ProcessSample(pid: 11, parentPID: 10, residentBytes: 300 * 1_048_576, name: "chrome_crashpad_handler",
                path: "/Applications/Visual Studio Code.app/Contents/Helpers/chrome_crashpad_handler", startSeconds: start, footprintBytes: 300 * 1_048_576,
                cpuNanoseconds: 0, diskReadBytes: 0, diskWrittenBytes: 0)]
        }
        let raw = samples()
        let apps = [AppIdentity(pid: 10, name: "Code", bundlePath: "/Applications/Visual Studio Code.app",
                                bundleIdentifier: "com.microsoft.VSCode")]
        let groups = AppGrouping.group(apps: apps, processes: raw)
        let entries = ProcessInventory.entries(processes: raw)
        for tick in 0...61 {
            state.observe(samples: raw, entries: entries, groups: groups, foreground: nil, now: Double(tick) * 10)
        }
        guard state.opportunities.count == 2,
              state.opportunities.filter(\.meetsDisplayThresholds).map(\.id) == [11],
              let candidate = state.opportunities.first(where: { $0.id == 11 }), candidate.eligible else { return false }
        guard state.recommendation(now: 610, pressure: .warning, panelVisible: false)?.id != nil,
              state.recommendation(now: 611, pressure: .warning, panelVisible: false) == nil else { return false }
        state.allow(candidate.entry, force: false)
        guard state.grants[candidate.identity] == false, state.automaticEnabled else { return false }
        state.observe(samples: raw, entries: entries, groups: groups, foreground: 10, now: 620)
        guard state.protectedPIDs.contains(11), state.opportunities.allSatisfy({ !$0.eligible }) else { return false }
        let restarted = samples(start: 101)
        state.observe(samples: restarted, entries: ProcessInventory.entries(processes: restarted),
                      groups: AppGrouping.group(apps: apps, processes: restarted), foreground: nil, now: 630)
        return state.grants.isEmpty && state.activity[11]?.idleSeconds == 0
    }
}
