import Foundation

public enum ProcessCategory: String, Codable, CaseIterable, Sendable {
    case claude = "Claude", codex = "Codex", chrome = "Chrome", safari = "Safari"
    case webkit = "Shared WebKit", blender = "Blender", localhost = "Localhost", vscode = "VS Code"
    case other = "Process"
}

public struct ProcessEntry: Identifiable, Codable, Sendable {
    public var id: Int32 { sample.pid }
    public let sample: ProcessSample
    public let category: ProcessCategory
    public let title: String
    public let context: String
    public let canStop: Bool
    public let blenderActivity: BlenderActivity?
    public let agentActivity: AgentActivity?
    public let developmentActivity: DevelopmentProcessActivity?
    public init(sample: ProcessSample, category: ProcessCategory, title: String, context: String,
                canStop: Bool, blenderActivity: BlenderActivity? = nil, agentActivity: AgentActivity? = nil,
                developmentActivity: DevelopmentProcessActivity? = nil) {
        self.sample = sample; self.category = category; self.title = title
        self.context = context; self.canStop = canStop; self.blenderActivity = blenderActivity
        self.agentActivity = agentActivity
        self.developmentActivity = developmentActivity
    }
    public var taskBlocksCleanup: Bool {
        (blenderActivity?.blocksCleanup ?? (category == .blender)) || developmentActivity?.blocksCleanup == true
    }
    public var canManuallyStopEmulator: Bool {
        canStop && !taskBlocksCleanup && developmentActivity?.kind == .headlessAndroidEmulator
    }
    public var canManuallyStopGradle: Bool {
        canStop && !taskBlocksCleanup && developmentActivity?.kind == .gradleDaemon && developmentActivity?.idleSince != nil
    }
    public var canManuallyStopLocalhost: Bool {
        category == .localhost && canStop && !taskBlocksCleanup &&
            (developmentActivity == nil || developmentActivity?.isOrphanedAntigravityHub == true) &&
            sample.pid > 1 && sample.startSeconds > 0 && !sample.path.isEmpty &&
            !sample.path.hasPrefix("/System/") && !sample.path.hasPrefix("/usr/libexec/") &&
            !sample.listeningPorts.isEmpty
    }

    /// Explicit server shutdown checks live port ownership rather than idle activity.
    public func requestLocalhostStop(force: Bool = false) -> Int32 {
        guard canManuallyStopLocalhost else { return EBUSY }
        return sample.requestLocalhostStop(force: force)
    }
    public var memoryBytes: UInt64 { sample.footprintBytes ?? sample.residentBytes }

    /// Positive evidence only: inactivity by itself never makes an arbitrary workload disposable.
    public var cleanupSafetyReason: String? {
        guard canStop, !taskBlocksCleanup else { return nil }
        // Gradle's own command listener is expected; generic servers remain excluded.
        if developmentActivity?.kind == .gradleDaemon, developmentActivity?.idleSince != nil {
            return "Gradle idle 10s+; its build cache can be recreated"
        }
        guard sample.listeningPorts.isEmpty, !sample.portsTruncated else { return nil }
        let executable = sample.path.split(separator: "/").last?.lowercased()
        if category == .blender, executable == "blender",
           blenderActivity?.task == .ready, blenderActivity?.unsavedChanges == false {
            return "Blender reports no job and no unsaved changes"
        }
        let path = sample.path.lowercased()
        let knownBundle = ["/google chrome.app/contents/", "/google chrome canary.app/contents/",
                           "/visual studio code.app/contents/", "/codex.app/contents/", "/claude.app/contents/"]
            .contains { path.contains($0) }
        if knownBundle, executable == "chrome_crashpad_handler" || executable == "crashpad_handler" {
            return "Crash-reporting helper; stopping it may disable crash reports"
        }
        return nil
    }

    public func matches(category selected: ProcessCategory?) -> Bool {
        selected == nil || category == selected ||
            (selected == .localhost && !sample.listeningPorts.isEmpty) ||
            (selected == .safari && category == .webkit)
    }

    public var detail: String {
        var parts = ["PID \(id)"]
        if !sample.listeningPorts.isEmpty {
            parts.append(sample.listeningPorts.map { ":\($0)" }.joined(separator: ", ") + (sample.portsTruncated ? ", …" : ""))
        }
        if !context.isEmpty { parts.append(context) }
        return parts.joined(separator: " · ")
    }
}

public enum ProcessInventory {
    public static let highMemoryThresholdBytes: UInt64 = 500 * 1_048_576

    /// Visibility depends only on individual memory use, not cleanup eligibility or category.
    public static func highMemoryEntries(processes: [ProcessSample]) -> [ProcessEntry] {
        let categorized = Dictionary(entries(processes: processes).map { ($0.id, $0) },
                                     uniquingKeysWith: { first, _ in first })
        return processes.compactMap { process -> ProcessEntry? in
            guard (process.footprintBytes ?? process.residentBytes) > highMemoryThresholdBytes else { return nil }
            if let entry = categorized[process.pid] { return entry }
            let executable = process.path.split(separator: "/").last.map(String.init) ?? process.name
            return ProcessEntry(sample: process, category: .other,
                                title: executable.isEmpty ? process.name : executable,
                                context: process.project, canStop: false)
        }.sorted {
            if $0.memoryBytes != $1.memoryBytes { return $0.memoryBytes > $1.memoryBytes }
            return $0.id < $1.id
        }
    }

    private static func directCategory(_ process: ProcessSample) -> ProcessCategory? {
        let path = process.path.lowercased()
        let executable = path.split(separator: "/").last.map(String.init) ?? process.name.lowercased()
        if executable == "claude" || path.contains("/claude.app/contents/") { return .claude }
        if executable == "codex" || executable == "codex-code-mode-host" || path.contains("/codex.app/contents/") { return .codex }
        if path.contains("/google chrome.app/contents/") || path.contains("/google chrome canary.app/contents/") { return .chrome }
        if path.contains("/safari.app/contents/") { return .safari }
        if path.contains("/blender.app/contents/") || executable == "blender" { return .blender }
        if path.contains("/webkit.framework/") { return .webkit }
        if path.contains("/visual studio code.app/contents/") { return .vscode }
        return nil
    }

    public static func entries(processes: [ProcessSample]) -> [ProcessEntry] {
        let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let direct = Dictionary(uniqueKeysWithValues: processes.compactMap { process in
            directCategory(process).map { (process.pid, $0) }
        })
        return processes.compactMap { process -> ProcessEntry? in
            if process.path.split(separator: "/").last?.lowercased() == "ramcleaner" { return nil }
            var category = direct[process.pid]
            var context = process.project
            if category == nil, !process.listeningPorts.isEmpty { category = .localhost }
            if category == nil {
                var parent = process.parentPID
                var visited: Set<Int32> = [process.pid]
                while parent > 1, visited.insert(parent).inserted {
                    if let ancestor = byPID[parent], let inherited = direct[parent], inherited != .webkit {
                        category = inherited
                        if context.isEmpty { context = ancestor.project }
                        break
                    }
                    guard let ancestor = byPID[parent] else { break }
                    parent = ancestor.parentPID
                }
            }
            if category == nil, process.path.lowercased().contains("/visual studio code.app/contents/") { category = .vscode }
            guard let category else { return nil }
            let executable = process.path.split(separator: "/").last.map(String.init) ?? process.name
            let title = executable.isEmpty ? process.name : executable
            // Unattributed content workers may still support an open page or another app.
            let sharedService = category == .webkit
            let systemListener = category == .localhost && (process.path.hasPrefix("/System/") || process.path.hasPrefix("/usr/libexec/"))
            return ProcessEntry(sample: process, category: category, title: title, context: context,
                                canStop: !sharedService && !systemListener && !process.path.isEmpty && process.startSeconds > 0)
        }.sorted {
            if $0.memoryBytes != $1.memoryBytes { return $0.memoryBytes > $1.memoryBytes }
            return $0.id < $1.id
        }
    }
}
