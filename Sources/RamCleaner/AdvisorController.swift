import AppKit
import Security
import RamCleanerCore

/// The Claude API key lives in the login Keychain, never in UserDefaults.
enum ClaudeKeychain {
    private static let query: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "RamCleaner.ClaudeAPIKey",
        kSecAttrAccount as String: "default",
    ]

    static func load() -> String? {
        var request = query
        request[kSecReturnData as String] = true
        request[kSecMatchLimit as String] = kSecMatchLimitOne
        var item: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &item) == errSecSuccess,
              let data = item as? Data, let key = String(data: data, encoding: .utf8), !key.isEmpty else { return nil }
        return key
    }

    @discardableResult
    static func save(_ key: String) -> Bool {
        delete()
        var item = query
        item[kSecValueData as String] = Data(key.utf8)
        item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }

    static func delete() { SecItemDelete(query as CFDictionary) }
}

/// Claude advisor state for the menu bar panel: analyzes on open, at most once per 5 minutes.
@MainActor
final class AdvisorState {
    enum Status: Equatable { case needsKey, off, idle, analyzing, ready, failed(String) }

    var scheduler = AdvisorScheduler()
    private(set) var hasKey = ClaudeKeychain.load() != nil
    var autoAnalyze = UserDefaults.standard.object(forKey: "claudeAutoAnalyze") as? Bool ?? true {
        didSet { UserDefaults.standard.set(autoAnalyze, forKey: "claudeAutoAnalyze") }
    }
    private(set) var report: AdvisorReport?
    private(set) var table: AdvisorRefTable?
    private var runStatus: Status = .idle
    /// Set when the panel opens; consumed by the first refresh that finishes afterwards, so Claude sees fresh data.
    var openPending = false

    var enabled: Bool { hasKey && autoAnalyze }
    var status: Status {
        if !hasKey { return .needsKey }
        if !autoAnalyze { return .off }
        return runStatus
    }

    func setKey(_ key: String?) -> Bool {
        let trimmed = key?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let ok: Bool
        if trimmed.isEmpty { ClaudeKeychain.delete(); ok = true } else { ok = ClaudeKeychain.save(trimmed) }
        hasKey = ClaudeKeychain.load() != nil
        resetResults()
        return ok
    }

    func resetResults() {
        scheduler.reset()
        report = nil; table = nil; runStatus = .idle
    }

    func begin(now: TimeInterval) {
        scheduler.started(now: now)
        runStatus = .analyzing
    }

    func succeeded(_ report: AdvisorReport, table: AdvisorRefTable, now: TimeInterval) {
        scheduler.succeeded(now: now)
        self.report = report; self.table = table
        runStatus = .ready
    }

    func failed(_ error: Error, now: TimeInterval) {
        if case AdvisorError.rateLimited(let retryAfter) = error {
            scheduler.failed(now: now, retryAfter: retryAfter ?? 60)
        } else {
            scheduler.failed(now: now)
        }
        runStatus = .failed(error.localizedDescription)
    }
}

extension MemoryMonitor {
    /// Same gates as the row's own button: Claude can only recommend what you could already click.
    func advisorActions(for entry: ProcessEntry) -> Set<AdvisorAction> {
        guard !isQuitting(entry.sample) else { return [] }
        if entry.canManuallyStopEmulator { return canStopEmulator(entry) ? [.stopEmulator] : [] }
        if entry.canManuallyStopGradle { return canStopGradle(entry) ? [.stopGradleDaemon] : [] }
        if entry.canManuallyStopLocalhost { return canStopLocalhost(entry) ? [.stopServer] : [] }
        if entry.developmentTool != nil, canStopDevelopmentTool(entry) { return [.stopDevTool] }
        let identity = ProcessIdentity(entry.sample)
        guard protectionReason(for: entry) == nil,
              cleanupOpportunities.contains(where: { $0.identity == identity }) else { return [] }
        return [.quitProcess]
    }

    func advisorEntry(_ identity: ProcessIdentity) -> ProcessEntry? {
        processes.first { ProcessIdentity($0.sample) == identity }
            ?? highMemoryProcesses.first { ProcessIdentity($0.sample) == identity }
    }

    private func advisorSimulator(deviceID: String, root: ProcessIdentity) -> SimulatorDevice? {
        manualSimulators.first { $0.id == deviceID && ProcessIdentity($0.root) == root }
    }

    func advisorAllowed(_ target: AdvisorTarget) -> Set<AdvisorAction> {
        switch target {
        case .process(let identity):
            return advisorEntry(identity).map(advisorActions) ?? []
        case .simulator(let deviceID, let root):
            guard let device = advisorSimulator(deviceID: deviceID, root: root), !isQuitting(device.root) else { return [] }
            return [.shutdownSimulator]
        case .agentChat:
            return [] // Chats are managed from the AI chats tab.
        }
    }

    /// Recomputed on every panel update, so buttons follow the live process list.
    func advisorResolution() -> AdvisorResolution? {
        guard let report = advisor.report, let table = advisor.table else { return nil }
        return AdvisorResolver.resolve(report, table: table, now: Date(), maxAge: 15 * 60) { advisorAllowed($0) }
    }

    /// Runs one suggestion through the same code path as the row's button. Re-checks before acting.
    @discardableResult
    func performAdvisorAction(_ suggestion: AdvisorSuggestion) -> Bool {
        guard suggestion.actionable, advisorAllowed(suggestion.target).contains(suggestion.action) else { return false }
        switch (suggestion.target, suggestion.action) {
        case (.simulator(let deviceID, let root), .shutdownSimulator):
            guard let device = advisorSimulator(deviceID: deviceID, root: root) else { return false }
            shutdownSimulator(device)
        case (.process(let identity), let action):
            guard let entry = advisorEntry(identity) else { return false }
            switch action {
            case .stopEmulator: stopEmulator(entry)
            case .stopGradleDaemon: stopGradle(entry)
            case .stopServer: stopLocalhost(entry)
            case .stopDevTool: stopDevelopmentTool(entry)
            case .quitProcess: quit(entry)
            default: return false
            }
        default: return false
        }
        return true
    }

    private func buildAdvisorSnapshot(memory: MemorySnapshot) -> (AdvisorSnapshot, AdvisorRefTable) {
        var builder = AdvisorSnapshotBuilder()
        let simulators = manualSimulators
        var seen = Set(simulators.map { ProcessIdentity($0.root) })
        for device in simulators {
            builder.addSimulator(device, canShutDown: !isQuitting(device.root), activity: simulatorActivity[device.id])
        }
        let cleanup = cleanupOpportunities.map(\.entry) + manualGradleDaemons + manualEmulators + manualLocalhosts + manualDevelopmentTools
        let candidates = (highMemoryProcesses + cleanup)
            .filter { seen.insert(ProcessIdentity($0.sample)).inserted }
            .sorted { $0.memoryBytes > $1.memoryBytes }
            .prefix(max(0, AdvisorSchema.maxItems - simulators.count))
        for entry in candidates {
            let identity = ProcessIdentity(entry.sample)
            let blocked = protectionReason(for: entry)
                ?? assistant.opportunities.first { $0.identity == identity }?.reason
            builder.addProcess(entry, activity: assistant.activity[entry.id],
                               allowed: advisorActions(for: entry).sorted { $0.rawValue < $1.rawValue },
                               blockedReason: blocked,
                               context: advisorContext(entry, origin: processOrigins[identity]))
        }
        let foreground = frontmostPID.flatMap { pid in processes.first { $0.id == pid } }
        return builder.build(memory: memory, foregroundApp: foreground?.title,
                             foregroundProject: foreground.map(\.sample.project).flatMap { $0.isEmpty ? nil : $0 })
    }

    /// What RamCleaner knows about the item beyond its numbers, e.g. that an editor extension restarts it.
    private func advisorContext(_ entry: ProcessEntry, origin: ProcessOriginSummary?) -> String? {
        let parts = [entry.developmentActivity?.explanation, origin?.message].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " ")
    }

    /// Writes the exact request body RamCleaner would send, without the API key, for comparing models offline.
    func writeAdvisorRequest(to url: URL) throws {
        guard let memory = snapshot else { throw CocoaError(.fileWriteUnknown) }
        let (snapshot, table) = buildAdvisorSnapshot(memory: memory)
        let request = try AdvisorAPI.makeRequest(snapshot: snapshot, table: table, apiKey: "")
        try (request.httpBody ?? Data()).write(to: url)
    }

    /// Called after each refresh. Analyzes once per panel open, unless the last analysis is under 5 minutes old.
    /// While the panel stays open, analyzes again when an item gains an action it lacked last time
    /// (e.g. a helper crosses its idle threshold), so Claude's verdict is never one it was forced into.
    func runAdvisorIfNeeded() {
        guard isVisible, !diagnosticMode, !processReadFailed, let memory = snapshot else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let opening = advisor.openPending
        advisor.openPending = false
        let onOpen = opening && advisor.scheduler.shouldAnalyzeOnOpen(enabled: advisor.enabled, now: now)
        let mayRerun = !onOpen && advisor.table != nil &&
            advisor.scheduler.shouldReanalyzeForNewActions(enabled: advisor.enabled, now: now)
        guard onOpen || mayRerun else { return }
        let (snapshot, table) = buildAdvisorSnapshot(memory: memory)
        guard !table.refs.isEmpty else { return }
        if !onOpen {
            guard let previous = advisor.table, previous.gainedActions(in: table) else { return }
        }
        guard let key = ClaudeKeychain.load() else { return }
        advisor.begin(now: now)
        onUpdate?()
        Task {
            do {
                let report = try await AdvisorAPI.analyze(snapshot: snapshot, table: table, apiKey: key)
                advisor.succeeded(report, table: table, now: ProcessInfo.processInfo.systemUptime)
            } catch {
                advisor.failed(error, now: ProcessInfo.processInfo.systemUptime)
            }
            onUpdate?()
        }
    }

    /// After settings change while the panel is open, analyze right away.
    func restartAdvisor() {
        advisor.resetResults()
        advisor.openPending = isVisible
        refresh()
    }
}
