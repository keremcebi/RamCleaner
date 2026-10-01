import AppKit
import RamCleanerCore

extension MemoryMonitor {
    var historyRules: HistoryRules {
        HistoryRules(thresholds: assistant.thresholds, enabled: assistant.enabled,
                     automaticEnabled: assistant.automaticEnabled, popupsEnabled: assistant.popupsEnabled,
                     snoozed: ProcessInfo.processInfo.systemUptime < assistant.snoozeUntil)
    }

    private func enqueueHistory(_ record: HistoryRecord) {
        guard !diagnosticMode, historyRecordingEnabled, !historyStopping else { return }
        let previous = historyWriteTask
        historyWriteTask = Task { [weak self, historyStore] in
            await previous?.value
            do {
                try await historyStore.append(record)
                if let self, self.historyError != nil { self.historyError = nil; self.onUpdate?() }
            } catch {
                if let self, self.historyError != error.localizedDescription {
                    self.historyError = error.localizedDescription
                    self.onUpdate?()
                }
            }
        }
    }

    func recordHistorySample(memory: MemorySnapshot?, samples: [ProcessSample]?, uptime: TimeInterval) {
        guard !diagnosticMode, historyRecordingEnabled, !historyStopping,
              historySampling.shouldRecord(now: uptime, pressure: memory?.pressure, processReadFailed: processReadFailed) else { return }
        let failed = processReadFailed
        let foreground = NSRunningApplication(processIdentifier: frontmostPID ?? 0)
        let monitored = Set(assistant.opportunities.map(\.id))
        let unmonitored = (samples ?? []).filter { !monitored.contains($0.pid) }.map { sample in
            ProcessEntry(sample: sample, category: .other,
                title: sample.path.split(separator: "/").last.map(String.init) ?? sample.name,
                context: "", canStop: !sample.path.isEmpty && sample.startSeconds > 0)
        }
        let additional = AssistantRanking.rank(entries: unmonitored,
            activity: assistant.activity, protectedPIDs: assistant.protectedPIDs, thresholds: assistant.thresholds)
        let archived = failed ? [] : (assistant.opportunities + additional).map {
            HistoricalProcess($0, protectedPIDs: assistant.protectedPIDs, grant: assistant.grants[$0.identity])
        }
        enqueueHistory(HistoryRecord(sessionID: historySessionID,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0",
            date: memory?.date ?? Date(), uptime: uptime, memory: memory,
            processReadFailed: failed, readableProcessCount: samples?.count, foregroundPID: frontmostPID,
            foregroundBundleIdentifier: foreground?.bundleIdentifier, panelVisible: isVisible, rules: historyRules,
            apps: failed ? [] : apps.map(HistoricalApp.init), processes: archived))
    }

    func recordHistoryEvent(_ event: HistoryEvent) {
        guard !diagnosticMode, historyRecordingEnabled, !historyStopping else { return }
        // Read system memory at the event, rather than associating a possibly old scan with an action.
        enqueueHistory(HistoryRecord(sessionID: historySessionID,
            appVersion: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0.1.0",
            memory: MemorySnapshot.read(), processReadFailed: processReadFailed, foregroundPID: frontmostPID,
            foregroundBundleIdentifier: NSRunningApplication(processIdentifier: frontmostPID ?? 0)?.bundleIdentifier,
            panelVisible: isVisible, rules: historyRules, event: event))
    }

    func setHistoryRecordingEnabled(_ enabled: Bool) {
        if !enabled { recordHistoryEvent(HistoryEvent(kind: .settingsChanged, message: "History recording paused.")) }
        historyRecordingEnabled = enabled
        UserDefaults.standard.set(enabled, forKey: "historyRecordingEnabled")
        if enabled {
            historySampling.reset()
            recordHistoryEvent(HistoryEvent(kind: .settingsChanged, message: "History recording enabled."))
            refresh()
        }
        onUpdate?()
    }

    func historySummary() async throws -> HistorySummary {
        await historyWriteTask?.value
        return try await historyStore.summary()
    }

    func exportHistory(to url: URL) async throws {
        await historyWriteTask?.value
        try await historyStore.export(to: url)
    }

    func clearHistory() async throws {
        await historyWriteTask?.value
        try await historyStore.clear()
        historySampling.reset()
    }

    func finishHistory() async {
        guard !diagnosticMode else { return }
        recordHistoryEvent(HistoryEvent(kind: .sessionEnded, message: "RamCleaner closed normally."))
        historyStopping = true
        await historyWriteTask?.value
        do { try await historyStore.checkpoint() }
        catch { historyError = error.localizedDescription }
    }
}
