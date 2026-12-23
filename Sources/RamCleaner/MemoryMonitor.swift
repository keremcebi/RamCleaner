import AppKit
import RamCleanerCore
import ServiceManagement
import UserNotifications
import Darwin

@MainActor
final class MemoryMonitor {
    let assistant = AssistantState()
    let advisor = AdvisorState()
    let diagnosticMode = CommandLine.arguments.contains("--smoke-test") || CommandLine.arguments.contains("--memory-profile")
    let historyStore = HistoryStore()
    let historySessionID = UUID().uuidString
    var historyRecordingEnabled = UserDefaults.standard.object(forKey: "historyRecordingEnabled") as? Bool ?? true
    var historyError: String?
    var historyWriteTask: Task<Void, Never>?
    var historySampling = HistorySamplingPolicy()
    var historyStopping = false
    var snapshot: MemorySnapshot?
    private(set) var processMemoryHistory = ProcessMemoryHistory()
    private(set) var memoryProcessReading: ProcessMemoryReading?
    var apps: [AppUsage] = []
    var processes: [ProcessEntry] = []
    private var simulatorDevices: [SimulatorDevice] = []
    private var simulatorTracker = SimulatorActivityTracker()
    /// By device ID; refreshed with each process scan.
    private(set) var simulatorActivity: [String: SimulatorActivity] = [:]
    private var highMemoryEntries: [ProcessEntry] = []
    private let originInspector = ProcessOriginInspector()
    private(set) var processOrigins: [ProcessIdentity: ProcessOriginSummary] = [:]
    var highMemoryProcesses: [ProcessEntry] {
        guard !processReadFailed, let sampled = lastProcessSampleUptime,
              ProcessInfo.processInfo.systemUptime - sampled <= 30 else { return [] }
        return highMemoryEntries
    }
    var sharedWebKitBytes: UInt64 = 0
    var sharedWebKitCount = 0
    var isRefreshing = false
    private(set) var isUserRefreshing = false
    var error: String?
    var actionMessage: String? { didSet { onUpdate?() } }
    var alertsEnabled = UserDefaults.standard.bool(forKey: "pressureAlerts") { didSet { onUpdate?() } }
    lazy var loginEnabled = SMAppService.mainApp.status == .enabled { didSet { onUpdate?() } }
    var frontmostPID: Int32?
    var processReadFailed = false
    var lastAppUpdate: Date?
    private(set) var lastProcessSampleUptime: TimeInterval?
    var onUpdate: (() -> Void)?
    private(set) var isVisible = false
    private var timer: Timer?
    private var pressureSource: DispatchSourceMemoryPressure?
    private var lastAlert = Date.distantPast
    private var previousPressure: MemoryPressure = .unknown
    private var pendingProcessRefresh = false
    private var pendingUserRefresh = false
    private var activationObserver: NSObjectProtocol?
    private var quitTimer: Timer?
    private var pendingQuits: [ProcessIdentity: PendingQuit] = [:]
    private var developmentStopRequests: Set<ProcessIdentity> = []
    /// When automatic shutdown was last tried for each boot, so one that will not stop is not retried every scan.
    private var autoShutdownAttempts: [ProcessIdentity: TimeInterval] = [:]

    private struct PendingQuit {
        enum Target { case process(ProcessEntry), app(AppUsage), forcedApp(AppUsage), xcodeHelper(ProcessSample), emulator(ProcessEntry), gradle(ProcessEntry), localhost(ProcessEntry), developmentTool(ProcessEntry), simulator(SimulatorDevice) }
        var attempt: QuitAttempt
        let target: Target
        var forceRequested = false
        let actionID: String
        /// RamCleaner started this itself, so messages and history must not call it manual.
        var automatic = false

        var name: String {
            switch target {
            case let .process(entry): return "\(entry.category.rawValue) PID \(entry.id)"
            case let .app(usage), let .forcedApp(usage): return usage.app.name
            case let .xcodeHelper(sample): return "\(URL(fileURLWithPath: sample.path).lastPathComponent) PID \(sample.pid)"
            case let .emulator(entry): return "Android emulator PID \(entry.id)"
            case let .gradle(entry): return "Gradle daemon PID \(entry.id)"
            case let .localhost(entry): return "Local server PID \(entry.id)"
            case let .developmentTool(entry): return "\(entry.developmentTool?.name ?? entry.title) PID \(entry.id)"
            case let .simulator(device): return "\(device.name) simulator"
            }
        }
    }

    func start() {
        assistant.onHistoryEvent = { [weak self] event in self?.recordHistoryEvent(event) }
        recordHistoryEvent(HistoryEvent(kind: .sessionStarted, message: "RamCleaner started."))
        activationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let pid = (notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication)?.processIdentifier
            Task { @MainActor in
                guard let self, let pid, pid != ProcessInfo.processInfo.processIdentifier else { return }
                self.frontmostPID = pid
                self.refresh()
            }
        }
        refresh()
        scheduleTimer()
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical], queue: .main)
        source.setEventHandler { [weak self] in
            Task { @MainActor in self?.refresh() }
        }
        source.resume()
        pressureSource = source
    }

    func setVisible(_ visible: Bool) {
        guard visible != isVisible else { return }
        isVisible = visible
        scheduleTimer()
        if visible {
            advisor.openPending = true
            refresh()
        } else {
            // Keep the latest process snapshot available; only the panel is released.
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
                guard let self, !self.isVisible else { return }
                OwnMemoryUsage.releaseUnusedAllocations()
            }
        }
    }

    private func scheduleTimer() {
        timer?.invalidate()
        let interval: TimeInterval = isVisible ? 1 : 5
        let refreshTimer = Timer(timeInterval: interval, repeats: true) { [weak self] _ in
            Task { @MainActor in
                guard let self else { return }
                self.refresh()
            }
        }
        refreshTimer.tolerance = isVisible ? 0.1 : 0.5
        // Continue refreshing while the user scrolls or interacts with the panel.
        RunLoop.main.add(refreshTimer, forMode: .common)
        timer = refreshTimer
    }

    func refresh(userInitiated: Bool = false) {
        guard !isRefreshing else {
            pendingProcessRefresh = true
            if userInitiated {
                pendingUserRefresh = true
                isUserRefreshing = true
                onUpdate?()
            }
            return
        }
        isRefreshing = true
        isUserRefreshing = userInitiated
        onUpdate?()
        let foreground = NSWorkspace.shared.frontmostApplication?.processIdentifier
        if foreground != ProcessInfo.processInfo.processIdentifier { frontmostPID = foreground }
        let identities = Self.runningApps()
        let sampleUptime = ProcessInfo.processInfo.systemUptime
        let originInspector = originInspector
        Task {
            let result = await Task.detached(priority: .utility) {
                let memory = MemorySnapshot.read()
                let memoryProcesses = ProcessSample.readMemoryProcesses()
                let processes = memoryProcesses?.userSamples
                let usage = processes.map { AppGrouping.group(apps: identities, processes: $0) }
                let webKit = processes.map { AppGrouping.unattributedWebKit(processes: $0, groups: usage ?? []) } ?? []
                let entries = processes.map { AgentActivityBridge.applying(
                    to: BlenderActivityBridge.applying(to: DevelopmentProcessBridge.applying(
                        to: ProcessInventory.entries(processes: $0), samples: $0)), samples: $0) } ?? []
                let enriched = Dictionary(entries.map { (ProcessIdentity($0.sample), $0) },
                                          uniquingKeysWith: { first, _ in first })
                let highMemory = processes.map { samples in
                    AgentActivityBridge.applying(to: BlenderActivityBridge.applying(
                        to: ProcessInventory.highMemoryEntries(processes: samples).map {
                            enriched[ProcessIdentity($0.sample)] ?? $0
                        }), samples: samples)
                } ?? []
                let origins = await originInspector.summaries(entries: highMemory, samples: processes ?? [], now: sampleUptime)
                let simulators = SimulatorDevice.read(samples: processes ?? [])
                let simulatorGPU = simulators.isEmpty ? nil : SimulatorActivityTracker.readGPU(samples: processes ?? [])
                return (memory, usage, webKit, entries, processes, highMemory, origins, memoryProcesses, simulators,
                        simulatorGPU)
            }.value
            isRefreshing = false
            // Keep the user's indicator active if their click queued another scan.
            isUserRefreshing = pendingUserRefresh
            acceptMemory(result.0)
            processReadFailed = result.1 == nil
            memoryProcessReading = result.7
            processMemoryHistory.prune(now: sampleUptime)
            if let usage = result.1 {
                processMemoryHistory.record(samples: result.7?.samples ?? [], apps: identities, now: sampleUptime)
                apps = usage
                self.processes = result.3
                simulatorDevices = result.8
                let frontmostBundle = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
                simulatorActivity = simulatorTracker.update(
                    devices: simulatorDevices, samples: result.4 ?? [], gpuNanoseconds: result.9,
                    simulatorAppInFront: frontmostBundle == "com.apple.iphonesimulator", now: sampleUptime)
                highMemoryEntries = result.5
                processOrigins = result.6
                sharedWebKitBytes = result.2.reduce(0) { $0 + $1.residentBytes }
                sharedWebKitCount = result.2.count
                lastAppUpdate = Date()
                lastProcessSampleUptime = sampleUptime
                assistant.observe(samples: result.4 ?? [], entries: self.processes, groups: apps,
                                  foreground: frontmostPID)
            }
            recordHistorySample(memory: result.0, samples: result.4, uptime: sampleUptime)
            runAssistant()
            runAdvisorIfNeeded()
            autoStopIdleChats()
            autoShutdownIdleSimulators()
            onUpdate?()
            if pendingProcessRefresh {
                let queuedByUser = pendingUserRefresh
                pendingProcessRefresh = false
                pendingUserRefresh = false
                refresh(userInitiated: queuedByUser)
            }
        }
    }

    private func acceptMemory(_ memory: MemorySnapshot?) {
        guard let memory else {
            error = "Memory readings are unavailable. Try refreshing."
            return
        }
        error = nil
        snapshot = memory
        checkAlert(memory.pressure)
    }

    static func runningApps() -> [AppIdentity] {
        NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular && !$0.isTerminated }.map {
            AppIdentity(pid: $0.processIdentifier, name: $0.localizedName ?? "App",
                        bundlePath: $0.bundleURL?.resolvingSymlinksInPath().path ?? "", bundleIdentifier: $0.bundleIdentifier)
        }
    }

    func protectionReason(for usage: AppUsage) -> String? {
        if usage.id == ProcessInfo.processInfo.processIdentifier { return "This app" }
        if usage.app.bundleIdentifier == "com.apple.finder" { return "Finder" }
        if usage.id == frontmostPID { return "In use" }
        return nil
    }

    /// Running regular apps whose main process is one of these processes, largest first.
    func runningApps(among identities: Set<ProcessMemoryIdentity>) -> [AppUsage] {
        apps.filter { usage in
            usage.id != ProcessInfo.processInfo.processIdentifier && usage.app.bundleIdentifier != "com.apple.finder" &&
                usage.mainProcess.map { identities.contains(ProcessMemoryIdentity($0)) } == true
        }
    }

    /// Why a user-requested app quit is not offered right now, or nil when it is.
    func quitBlockReason(for usage: AppUsage) -> String? {
        if let sample = usage.mainProcess, isQuitting(sample) { return "\(usage.app.name) is already quitting." }
        // The user asked to quit it already; a stuck app is often the one in front.
        if canForceQuit(usage) { return nil }
        switch protectionReason(for: usage) {
        case nil: break
        case "In use": return "\(usage.app.name) is the app you were using. Switch to another app first."
        case let reason?: return "\(usage.app.name) is protected (\(reason))."
        }
        return nil
    }

    /// Xcode background helpers that keep running after Xcode quits and start again when needed.
    static let xcodeHelperNames: Set<String> = ["Xcode Service", "SWBBuildService", "XCBBuildService",
                                                "SourceKitService", "com.apple.dt.SKAgent"]

    /// Leftover Xcode helpers among these processes, offered only while Xcode and xcodebuild are not running.
    /// SourceKitService is left alone while sourcekit-lsp (for example VS Code's Swift support) may be using it.
    func leftoverXcodeHelpers(among identities: Set<ProcessMemoryIdentity>) -> [ProcessSample] {
        xcodeHelpers(among: identities, includingPending: false)
    }

    private func xcodeHelpers(among identities: Set<ProcessMemoryIdentity>, includingPending: Bool) -> [ProcessSample] {
        guard !processReadFailed, let sampled = lastProcessSampleUptime,
              ProcessInfo.processInfo.systemUptime - sampled <= 30 else { return [] }
        // Every readable process you own; `processes` holds only categorized developer processes.
        let samples = memoryProcessReading?.userSamples ?? []
        let executables = Set(samples.map { URL(fileURLWithPath: $0.path).lastPathComponent })
        // Look for Xcode's own process: Launch Services can keep listing an Xcode that has exited.
        guard !executables.contains("xcodebuild"), !executables.contains("Xcode") else { return [] }
        let sourceKitInUse = executables.contains("sourcekit-lsp")
        return samples.filter { sample in
            let name = URL(fileURLWithPath: sample.path).lastPathComponent
            return identities.contains(ProcessMemoryIdentity(sample)) && Self.xcodeHelperNames.contains(name) &&
                sample.path.range(of: #"/Xcode[^/]*\.app/Contents/"#, options: .regularExpression) != nil &&
                !(sourceKitInUse && name == "SourceKitService") && (includingPending || !isQuitting(sample))
        }
    }

    /// Stops leftover Xcode helpers; each is checked again first and force quit after 20 seconds only if Xcode is still closed.
    func stopXcodeHelpers(_ samples: [ProcessSample]) {
        let current = leftoverXcodeHelpers(among: Set(samples.map(ProcessMemoryIdentity.init)))
        guard !current.isEmpty else {
            actionMessage = "Xcode helpers not stopped: Xcode is open, a build is running, or they already exited."
            refresh(); return
        }
        for sample in current {
            beginQuit(sample: sample, target: .xcodeHelper(sample)) { sample.requestStop() }
        }
        if current.count > 1 { actionMessage = "Waiting for \(current.count) Xcode helpers to stop." }
    }

    /// Apps that did not quit within 20 seconds of a user-requested Quit, by main-process identity.
    private var forceQuitOffers: Set<ProcessIdentity> = []

    func canForceQuit(_ usage: AppUsage) -> Bool {
        guard let sample = usage.mainProcess else { return false }
        return forceQuitOffers.contains(ProcessIdentity(sample)) && !isQuitting(sample)
    }

    /// Force quit, offered only after a normal Quit timed out and confirmed by the user. Unsaved changes are lost.
    func forceQuit(_ usage: AppUsage) {
        guard let sample = usage.mainProcess, canForceQuit(usage),
              let app = NSRunningApplication(processIdentifier: usage.id), !app.isTerminated,
              app.bundleURL?.resolvingSymlinksInPath().path == usage.app.bundlePath,
              app.bundleIdentifier == usage.app.bundleIdentifier,
              usage.id != ProcessInfo.processInfo.processIdentifier,
              app.bundleIdentifier != "com.apple.finder" else {
            actionMessage = "This app has already exited or changed. Refreshing the list."
            refresh(); return
        }
        forceQuitOffers.remove(ProcessIdentity(sample))
        // Signals only this exact process (PID, start time and path are checked).
        beginQuit(sample: sample, target: .forcedApp(usage)) { sample.requestStop(force: true) }
    }

    func protectionReason(for entry: ProcessEntry) -> String? {
        if entry.id == ProcessInfo.processInfo.processIdentifier { return "This app" }
        if entry.id == frontmostPID { return "In use" }
        if assistant.protectedPIDs.contains(entry.id) { return "In use" }
        if !entry.canStop { return entry.category == .webkit ? "Shared" : "Read only" }
        return nil
    }

    var cleanupOpportunities: [OptimizationOpportunity] {
        guard !processReadFailed, let sampled = lastProcessSampleUptime,
              ProcessInfo.processInfo.systemUptime - sampled <= 30 else { return [] }
        let foreground = NSWorkspace.shared.frontmostApplication
        let bundle = foreground?.bundleURL?.resolvingSymlinksInPath().path
        return assistant.opportunities.filter { opportunity in
            let entry = opportunity.entry
            let foregroundHelper = bundle.map { entry.sample.path.hasPrefix($0 + "/") } ?? false
            return opportunity.meetsDisplayThresholds && protectionReason(for: entry) == nil &&
                entry.id != foreground?.processIdentifier && !foregroundHelper
        }
    }

    var agentHosts: [AgentHostSummary] {
        guard !processReadFailed, let sampled = lastProcessSampleUptime,
              ProcessInfo.processInfo.systemUptime - sampled <= 30 else { return [] }
        return AgentHostSummary.group(entries: processes)
    }

    /// Chats idle this long are stopped without asking, whether or not the panel is open.
    static let autoStopIdleChatSeconds: TimeInterval = 15 * 60
    /// Chat keys ("pid:start:micro:chatID") being stopped automatically.
    private(set) var autoStoppingChats: Set<String> = []

    /// Stops finished chats inactive for 15+ minutes, and unknown-state Claude chats quiet for 15+ minutes.
    private func autoStopIdleChats() {
        guard !diagnosticMode else { return }
        let now = ProcessInfo.processInfo.systemUptime
        let quiet = assistant.agentQuietActivity
        let targets = agentHosts.flatMap { host in
            (host.stoppableIdleChats(minimumIdleSeconds: Self.autoStopIdleChatSeconds, now: now) +
             host.stoppableUnknownChats(processActivity: quiet, minimumQuietSeconds: Self.autoStopIdleChatSeconds))
                .map { (host: host, chat: $0,
                        key: "\(host.sample.pid):\(host.sample.startSeconds):\(host.sample.startMicroseconds):\($0.id)") }
        }.filter { autoStoppingChats.insert($0.key).inserted }
        guard !targets.isEmpty else { return }
        // Freeze each host's memory and processes from this scan, to measure what the stop frees.
        var before: [String: UInt64] = [:]
        var members: [String: Set<ProcessIdentity>] = [:]
        var hostKeyByChat: [String: String] = [:]
        for target in targets {
            let hostKey = Self.agentHostKey(target.host)
            before[hostKey] = target.host.footprintBytes
            if members[hostKey] == nil { members[hostKey] = hostMembers(target.host) }
            hostKeyByChat[target.key] = hostKey
        }
        // Different hosts stop at the same time; chats that share a host go one after another.
        let byHost = Dictionary(grouping: targets, by: { "\($0.host.sample.pid):\($0.host.sample.startSeconds)" }).values
        Task {
            let results = await withTaskGroup(of: [(key: String, ok: Bool, message: String)].self) { group in
                for hostTargets in byHost {
                    let items = hostTargets.map { (host: $0.host, chat: $0.chat, key: $0.key) }
                    group.addTask(priority: .utility) {
                        items.map { item in
                            let result = AgentChatStopper.stop(host: item.host, chat: item.chat)
                            return (key: item.key, ok: result.ok, message: result.message)
                        }
                    }
                }
                var all: [(key: String, ok: Bool, message: String)] = []
                for await hostResults in group { all += hostResults }
                return all
            }
            let stopped = results.filter(\.ok).count
            let failure = results.first { !$0.ok }?.message
            let stoppedText = "Automatically stopped \(stopped) AI chat\(stopped == 1 ? "" : "s") idle for 15+ minutes."
            let measuringText = stoppedText + " Measuring freed memory…" + (failure.map { " \($0)" } ?? "")
            if stopped > 0 || failure != nil {
                actionMessage = stopped > 0 ? measuringText : "Automatic idle chat stop failed: \(failure ?? "")"
            }
            refresh()
            // Keep failed keys blocked for a while so a chat that will not stop is not retried every scan.
            let failed = Set(results.filter { !$0.ok }.map(\.key))
            autoStoppingChats.subtract(results.filter(\.ok).map(\.key))
            if stopped > 0 {
                // Count each host once, even when several of its chats were stopped.
                let stoppedHosts = Set(results.filter(\.ok).compactMap { hostKeyByChat[$0.key] })
                let stoppedBefore = before.filter { stoppedHosts.contains($0.key) }
                let freed = await measureFreedMemory(before: stoppedBefore,
                                                     members: members.filter { stoppedHosts.contains($0.key) })
                let freedText = freed.map { " Freed \(MemoryFormatting.bytes($0))." }
                    ?? " Freed ~\(MemoryFormatting.bytes(Self.saturatingSum(stoppedBefore.values))) (estimate)."
                // A newer message may have replaced this one meanwhile; leave it alone then.
                if actionMessage == measuringText {
                    actionMessage = stoppedText + freedText + (failure.map { " \($0)" } ?? "")
                }
            }
            if !failed.isEmpty {
                try? await Task.sleep(for: .seconds(5 * 60))
                autoStoppingChats.subtract(failed)
            }
        }
    }

    var manualSimulators: [SimulatorDevice] {
        guard !processReadFailed, let sampled = lastProcessSampleUptime,
              ProcessInfo.processInfo.systemUptime - sampled <= 30 else { return [] }
        return simulatorDevices
    }

    func simulator(for entry: ProcessEntry) -> SimulatorDevice? {
        manualSimulators.first { ProcessIdentity($0.root) == ProcessIdentity(entry.sample) }
    }

    private static let autoShutdownRetrySeconds: TimeInterval = 5 * 60

    /// Shuts down simulators that were observed idle, with no tool attached, for 10+ minutes.
    private func autoShutdownIdleSimulators() {
        guard !diagnosticMode else { return }
        let now = ProcessInfo.processInfo.systemUptime
        autoShutdownAttempts = autoShutdownAttempts.filter { now - $0.value < Self.autoShutdownRetrySeconds }
        for device in manualSimulators where simulatorActivity[device.id]?.canAutoShutDown == true {
            let identity = ProcessIdentity(device.root)
            guard autoShutdownAttempts[identity] == nil, !isQuitting(device.root) else { continue }
            autoShutdownAttempts[identity] = now
            shutdownSimulator(device, automatic: true)
        }
    }

    func shutdownSimulator(_ device: SimulatorDevice, automatic: Bool = false) {
        guard manualSimulators.contains(where: {
            $0.id == device.id && $0.deviceSetPath == device.deviceSetPath &&
                ProcessIdentity($0.root) == ProcessIdentity(device.root)
        }) else {
            actionMessage = "Simulator shutdown canceled: the device has stopped or changed."
            refresh(); return
        }
        let identity = ProcessIdentity(device.root)
        guard !isQuitting(device.root) else { return }
        developmentStopRequests.insert(identity)
        actionMessage = automatic ? "Shutting down \(device.name) (\(device.runtime)), idle for 10+ minutes…"
            : "Shutting down \(device.name) (\(device.runtime))…"
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                device.requestShutdown()
            }.value
            developmentStopRequests.remove(identity)
            completeQuitRequest(sample: device.root, target: .simulator(device),
                                actionID: UUID().uuidString, result: result, automatic: automatic)
            onUpdate?()
        }
    }

    var manualEmulators: [ProcessEntry] {
        guard !processReadFailed, let sampled = lastProcessSampleUptime,
              ProcessInfo.processInfo.systemUptime - sampled <= 30 else { return [] }
        return processes.filter(\.canManuallyStopEmulator)
    }

    var manualGradleDaemons: [ProcessEntry] {
        guard !processReadFailed, let sampled = lastProcessSampleUptime,
              ProcessInfo.processInfo.systemUptime - sampled <= 30 else { return [] }
        return processes.filter(\.canManuallyStopGradle)
    }

    var manualLocalhosts: [ProcessEntry] {
        guard !processReadFailed, let sampled = lastProcessSampleUptime,
              ProcessInfo.processInfo.systemUptime - sampled <= 30 else { return [] }
        return processes.filter(\.canManuallyStopLocalhost)
    }

    func canStopLocalhost(_ entry: ProcessEntry) -> Bool {
        // An explicit server stop remains available while its parent editor is in use.
        entry.canManuallyStopLocalhost && entry.id != ProcessInfo.processInfo.processIdentifier &&
            entry.id != frontmostPID && entry.id != NSWorkspace.shared.frontmostApplication?.processIdentifier &&
            manualLocalhosts.contains { ProcessIdentity($0.sample) == ProcessIdentity(entry.sample) }
    }

    func stopLocalhost(_ entry: ProcessEntry) {
        guard canStopLocalhost(entry), let current = manualLocalhosts.first(where: {
            ProcessIdentity($0.sample) == ProcessIdentity(entry.sample)
        }) else {
            actionMessage = "Server stop canceled: this process is no longer available."
            refresh(); return
        }
        beginQuit(sample: current.sample, target: .localhost(current)) {
            current.requestLocalhostStop()
        }
    }

    /// Recognized developer helpers over 500 MB that have stayed idle; see IdleDevelopmentTool.
    var manualDevelopmentTools: [ProcessEntry] {
        highMemoryProcesses.filter(canStopDevelopmentTool)
    }

    func canStopDevelopmentTool(_ entry: ProcessEntry) -> Bool {
        entry.id != ProcessInfo.processInfo.processIdentifier && entry.id != frontmostPID &&
            entry.id != NSWorkspace.shared.frontmostApplication?.processIdentifier &&
            !assistant.protectedPIDs.contains(entry.id) &&
            entry.canManuallyStopDevelopmentTool(activity: assistant.activity[entry.id]) &&
            highMemoryProcesses.contains { ProcessIdentity($0.sample) == ProcessIdentity(entry.sample) }
    }

    func stopDevelopmentTool(_ entry: ProcessEntry) {
        guard canStopDevelopmentTool(entry), let current = highMemoryProcesses.first(where: {
            ProcessIdentity($0.sample) == ProcessIdentity(entry.sample)
        }) else {
            actionMessage = "Stop canceled: this helper is no longer idle or available."
            refresh(); return
        }
        let activity = assistant.activity[current.id]
        beginQuit(sample: current.sample, target: .developmentTool(current)) {
            DevelopmentProcessBridge.requestDevelopmentToolStop(current, activity: activity)
        }
    }

    func canStopGradle(_ entry: ProcessEntry) -> Bool {
        entry.canManuallyStopGradle && protectionReason(for: entry) == nil &&
            entry.id != NSWorkspace.shared.frontmostApplication?.processIdentifier &&
            manualGradleDaemons.contains { ProcessIdentity($0.sample) == ProcessIdentity(entry.sample) }
    }

    func stopGradle(_ entry: ProcessEntry) {
        guard canStopGradle(entry), let current = manualGradleDaemons.first(where: {
            ProcessIdentity($0.sample) == ProcessIdentity(entry.sample)
        }) else {
            actionMessage = "Gradle stop canceled: this daemon is no longer idle or available."
            refresh(); return
        }
        beginQuit(sample: current.sample, target: .gradle(current)) {
            DevelopmentProcessBridge.requestGradleStop(current)
        }
    }

    func canStopEmulator(_ entry: ProcessEntry) -> Bool {
        entry.canManuallyStopEmulator && entry.id != ProcessInfo.processInfo.processIdentifier &&
            entry.id != NSWorkspace.shared.frontmostApplication?.processIdentifier &&
            manualEmulators.contains { ProcessIdentity($0.sample) == ProcessIdentity(entry.sample) }
    }

    func stopEmulator(_ entry: ProcessEntry) {
        guard canStopEmulator(entry) else {
            actionMessage = "Emulator stop canceled: the process changed or is no longer available."
            refresh(); return
        }
        let identity = ProcessIdentity(entry.sample)
        guard !isQuitting(entry.sample) else { return }
        developmentStopRequests.insert(identity)
        actionMessage = "Requesting Android shutdown for emulator PID \(entry.id)…"
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                DevelopmentProcessBridge.requestEmulatorStop(entry)
            }.value
            developmentStopRequests.remove(identity)
            completeQuitRequest(sample: entry.sample, target: .emulator(entry),
                                actionID: UUID().uuidString, result: result)
            onUpdate?()
        }
    }

    private func cleanupEntry(for sample: ProcessSample) -> ProcessEntry? {
        guard let entry = cleanupOpportunities.first(where: { $0.identity == ProcessIdentity(sample) })?.entry,
              BlenderActivityBridge.allowsAutomaticCleanup(entry, entries: processes) else { return nil }
        return entry
    }

    func isQuitting(_ sample: ProcessSample) -> Bool {
        pendingQuits[ProcessIdentity(sample)] != nil || developmentStopRequests.contains(ProcessIdentity(sample))
    }

    func quit(_ entry: ProcessEntry) {
        guard let current = cleanupEntry(for: entry.sample) else {
            actionMessage = "Quit canceled: this process is no longer a safe idle cleanup candidate."
            recordHistoryEvent(HistoryEvent(kind: .actionRejected, message: actionMessage!, identity: ProcessIdentity(entry.sample)))
            refresh()
            return
        }
        beginQuit(sample: current.sample, target: .process(current)) {
            DevelopmentProcessBridge.requestIdleStop(current)
        }
    }

    func quit(_ usage: AppUsage) {
        guard let app = NSRunningApplication(processIdentifier: usage.id), !app.isTerminated,
              app.bundleURL?.resolvingSymlinksInPath().path == usage.app.bundlePath,
              app.bundleIdentifier == usage.app.bundleIdentifier else {
            actionMessage = "This app has already exited or changed. Refreshing the list."
            refresh(); return
        }
        // Recheck at action time; the foreground app may have changed since the sample.
        guard usage.id != ProcessInfo.processInfo.processIdentifier,
              app.bundleIdentifier != "com.apple.finder",
              usage.id != frontmostPID,
              usage.id != NSWorkspace.shared.frontmostApplication?.processIdentifier else {
            actionMessage = "Switch away from this app before requesting a quit."
            return
        }
        guard let sample = usage.mainProcess else {
            actionMessage = "Could not verify \(usage.app.name)'s process. Refreshing the list."
            refresh(); return
        }
        beginQuit(sample: sample, target: .app(usage)) {
            // A normal Quit, like Command-Q: the app may ask to save first. It is never force quit.
            app.terminate() ? 0 : EPERM
        }
    }

    private func beginQuit(sample: ProcessSample, target: PendingQuit.Target, request: () -> Int32) {
        let identity = ProcessIdentity(sample)
        guard pendingQuits[identity] == nil else { return }
        let actionID = UUID().uuidString
        let status = sample.terminationStatus()
        guard status == 0 else {
            actionMessage = status == ESRCH ? "This process exited or changed. Refreshing the list."
                : "Could not verify this process: \(String(cString: strerror(status)))."
            recordHistoryEvent(HistoryEvent(kind: .actionRejected, message: actionMessage!,
                identity: identity, actionID: actionID, result: status, outcome: .failed))
            refresh(); return
        }
        let result = request()
        completeQuitRequest(sample: sample, target: target, actionID: actionID, result: result)
    }

    private func completeQuitRequest(sample: ProcessSample, target: PendingQuit.Target, actionID: String, result: Int32,
                                     automatic: Bool = false) {
        let identity = ProcessIdentity(sample)
        let now = ProcessInfo.processInfo.systemUptime
        let kind = automatic ? "Automatic" : "Manual"
        recordHistoryEvent(HistoryEvent(kind: result != 0 ? .actionRejected : automatic ? .automaticStopRequested : .manualStopRequested,
            message: result == 0 ? "\(kind) quit requested." : "\(kind) quit rejected by the native activity/identity check.",
            identity: identity, actionID: actionID, result: result,
            previousFootprintBytes: sample.footprintBytes ?? sample.residentBytes))
        guard result == 0 else {
            actionMessage = result == ESRCH ? "This process exited or changed. Refreshing the list."
                : "Could not request quit: \(String(cString: strerror(result)))."
            if case .emulator = target {
                switch result {
                case ENOENT: actionMessage = "Emulator stop failed: adb is missing from this emulator's Android SDK."
                case ETIMEDOUT: actionMessage = "Emulator stop failed: Android's shutdown command timed out."
                case EBUSY: actionMessage = "Emulator stop canceled: its process, console port, or device identity could not be verified."
                default: actionMessage = "Emulator stop failed: Android rejected the shutdown command (\(String(cString: strerror(result))))."
                }
            }
            if case .simulator = target {
                switch result {
                case ENOENT: actionMessage = "Simulator shutdown failed: Xcode command-line tools are unavailable."
                case ETIMEDOUT: actionMessage = "Simulator shutdown timed out. Refresh to check the device."
                case EBUSY: actionMessage = "Simulator shutdown canceled: its boot or device identity changed."
                default: actionMessage = "Simulator shutdown failed: Xcode could not shut down the selected device."
                }
            }
            if case .developmentTool = target, result == EBUSY {
                actionMessage = "Stop canceled: this helper became active again."
            }
            if case .localhost = target, result == EBUSY {
                actionMessage = "Server stop canceled: this process no longer owns the listed listening ports."
            }
            refresh(); return
        }
        var pending = PendingQuit(attempt: QuitAttempt(sample: sample, now: now), target: target, actionID: actionID,
                                  automatic: automatic)
        if case .forcedApp = target { pending.forceRequested = true }
        pendingQuits[identity] = pending
        switch target {
        case .emulator, .gradle, .simulator:
            actionMessage = "Waiting for \(pending.name) to stop."
        case .app:
            actionMessage = "Waiting for \(pending.name) to quit."
        case .forcedApp:
            actionMessage = "Force quit requested for \(pending.name). Waiting for exit…"
        case .process, .localhost, .developmentTool, .xcodeHelper:
            actionMessage = "Waiting for \(pending.name) to quit. Force quit after 20 seconds."
        }
        if quitTimer == nil {
            let timer = Timer(timeInterval: 0.25, repeats: true) { [weak self] _ in
                Task { @MainActor in self?.checkPendingQuits() }
            }
            RunLoop.main.add(timer, forMode: .common)
            quitTimer = timer
        }
    }

    private func checkPendingQuits() {
        let now = ProcessInfo.processInfo.systemUptime
        for identity in Array(pendingQuits.keys) {
            guard var pending = pendingQuits[identity] else { continue }
            let status = pending.attempt.sample.terminationStatus()
            guard status == 0 || status == ESRCH else {
                finishQuit(identity, message: "Could not verify \(pending.name): \(String(cString: strerror(status))). Quit canceled.", outcome: .failed)
                continue
            }
            switch pending.attempt.advance(now: now, isRunning: status == 0) {
            case .waiting: break
            case .exited:
                var message = "\(pending.name) \(pending.forceRequested ? "was force quit" : "exited")."
                if pending.automatic, case let .simulator(device) = pending.target {
                    message = "Automatically shut down \(device.name), idle for 10+ minutes. It was using \(MemoryFormatting.bytes(device.memoryBytes))."
                }
                finishQuit(identity, message: message, outcome: .exited)
            case .timedOut:
                finishQuit(identity, message: "\(pending.name) is still running after force quit. Try Activity Monitor.", outcome: .unconfirmed)
            case .forceStop:
                // Protection can change while waiting. Never escalate to a newly protected process.
                let protection: String?
                var signalSample = pending.attempt.sample
                switch pending.target {
                case let .process(entry):
                    guard let current = cleanupEntry(for: entry.sample) else {
                        finishQuit(identity, message: "Force quit canceled for \(pending.name): cleanup safety or idle state changed.", outcome: .canceled)
                        continue
                    }
                    signalSample = current.sample
                    protection = protectionReason(for: current)
                case let .app(usage):
                    // The app may be waiting on a save prompt; killing it would lose that work.
                    forceQuitOffers.insert(identity)
                    finishQuit(identity, message: "\(usage.app.name) is still open after 20 seconds. It may be asking to save changes. Switch to it, or use Force Quit in its chart group.", outcome: .unconfirmed)
                    continue
                case .forcedApp:
                    finishQuit(identity, message: "\(pending.name) is still running after force quit. Try Activity Monitor.", outcome: .unconfirmed)
                    continue
                case let .xcodeHelper(sample):
                    guard !xcodeHelpers(among: [ProcessMemoryIdentity(sample)], includingPending: true).isEmpty else {
                        finishQuit(identity, message: "Force quit canceled for \(pending.name): Xcode or a build started.", outcome: .canceled)
                        continue
                    }
                    protection = nil
                case let .localhost(entry):
                    guard canStopLocalhost(entry) else {
                        finishQuit(identity, message: "Force quit canceled for \(pending.name): server is no longer available or is in use.", outcome: .canceled)
                        continue
                    }
                    protection = nil
                case .developmentTool:
                    guard let current = highMemoryProcesses.first(where: { ProcessIdentity($0.sample) == identity }),
                          canStopDevelopmentTool(current) else {
                        finishQuit(identity, message: "Force quit canceled for \(pending.name): it is active again or no longer available.", outcome: .canceled)
                        continue
                    }
                    protection = nil
                case .emulator, .gradle, .simulator:
                    finishQuit(identity, message: "\(pending.name) has not stopped after 20 seconds. Try Activity Monitor.", outcome: .unconfirmed)
                    continue
                }
                guard protection == nil,
                      identity.pid != NSWorkspace.shared.frontmostApplication?.processIdentifier else {
                    finishQuit(identity, message: "Force quit canceled for \(pending.name): app is now in use or protected.", outcome: .canceled)
                    continue
                }
                let result: Int32
                switch pending.target {
                case let .process(entry):
                    // Use the latest observation and fresh daemon evidence for escalation.
                    guard let current = cleanupEntry(for: entry.sample) else {
                        finishQuit(identity, message: "Force quit canceled: cleanup state changed.", outcome: .canceled)
                        continue
                    }
                    result = DevelopmentProcessBridge.requestIdleStop(current, force: true)
                case .app, .forcedApp: continue
                case let .xcodeHelper(sample): result = sample.requestStop(force: true)
                case let .localhost(entry): result = entry.requestLocalhostStop(force: true)
                case .developmentTool:
                    guard let current = highMemoryProcesses.first(where: { ProcessIdentity($0.sample) == identity }) else {
                        finishQuit(identity, message: "Force quit canceled: \(pending.name) changed.", outcome: .canceled)
                        continue
                    }
                    result = DevelopmentProcessBridge.requestDevelopmentToolStop(
                        current, activity: assistant.activity[current.id], force: true)
                case .emulator, .gradle, .simulator: continue
                }
                recordHistoryEvent(HistoryEvent(kind: result == 0 ? .manualForceRequested : .actionRejected,
                    message: result == 0 ? "Manual force quit requested." : "Force quit rejected by the native check.",
                    identity: identity, actionID: pending.actionID, result: result))
                if result == 0 {
                    pending.forceRequested = true
                    pendingQuits[identity] = pending
                    actionMessage = "Force quit requested for \(pending.name). Waiting for exit…"
                } else {
                    finishQuit(identity, message: result == ESRCH ? "\(pending.name) exited or changed."
                        : "Could not force quit \(pending.name): \(String(cString: strerror(result))).",
                        outcome: result == ESRCH ? .exitedOrIdentityChanged : .failed)
                }
            }
        }
    }

    private func finishQuit(_ identity: ProcessIdentity, message: String, outcome: HistoryEvent.Outcome) {
        let pending = pendingQuits.removeValue(forKey: identity)
        let kind: HistoryEvent.Kind = pending?.automatic != true ? .manualQuitFinished
            : outcome == .exited ? .automaticExitObserved : .automaticExitUnconfirmed
        recordHistoryEvent(HistoryEvent(kind: kind, message: message,
            identity: identity, actionID: pending?.actionID, outcome: outcome))
        if pendingQuits.isEmpty {
            quitTimer?.invalidate()
            quitTimer = nil
        }
        actionMessage = message
        refresh()
    }

    func setLoginEnabled(_ enabled: Bool) {
        do {
            if enabled { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            loginEnabled = SMAppService.mainApp.status == .enabled
            if SMAppService.mainApp.status == .requiresApproval {
                actionMessage = "Allow RamCleaner in System Settings → General → Login Items."
                SMAppService.openSystemSettingsLoginItems()
            }
        } catch {
            actionMessage = "Could not change launch at login: \(error.localizedDescription)"
            loginEnabled = SMAppService.mainApp.status == .enabled
        }
    }

    func setAlertsEnabled(_ enabled: Bool) {
        guard enabled else {
            alertsEnabled = false
            UserDefaults.standard.set(false, forKey: "pressureAlerts")
            return
        }
        UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { [weak self] granted, _ in
            Task { @MainActor [weak self] in
                self?.alertsEnabled = granted
                UserDefaults.standard.set(granted, forKey: "pressureAlerts")
                if !granted { self?.actionMessage = "Enable notifications for RamCleaner in System Settings." }
            }
        }
    }

    private func checkAlert(_ pressure: MemoryPressure) {
        defer { previousPressure = pressure }
        guard alertsEnabled, !isVisible, pressure == .warning || pressure == .critical,
              pressure != previousPressure, Date().timeIntervalSince(lastAlert) > 600 else { return }
        lastAlert = Date()
        let content = UNMutableNotificationContent()
        content.title = pressure.title
        content.body = "Review unused apps in RamCleaner. Close unused editor windows or browser tabs, or save and quit an idle Blender scene."
        content.sound = .default
        UNUserNotificationCenter.current().add(UNNotificationRequest(identifier: "memory-pressure", content: content, trigger: nil))
    }

    func openActivityMonitor() {
        NSWorkspace.shared.open(URL(fileURLWithPath: "/System/Applications/Utilities/Activity Monitor.app"))
    }

    func openChromePerformanceSettings() {
        guard let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.Chrome"),
              let settingsURL = URL(string: "chrome://settings/performance") else {
            actionMessage = "Google Chrome is not installed."
            return
        }
        NSWorkspace.shared.open([settingsURL], withApplicationAt: appURL, configuration: .init()) { [weak self] _, error in
            if error != nil {
                Task { @MainActor [weak self] in
                    self?.actionMessage = "Open Chrome → Settings → Performance to enable Memory Saver."
                }
            }
        }
    }
}
