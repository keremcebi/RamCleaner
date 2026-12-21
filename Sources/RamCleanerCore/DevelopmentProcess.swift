import Foundation
import Darwin

public enum DevelopmentProcessKind: String, Codable, Sendable {
    case gradleDaemon, headlessAndroidEmulator
}

/// Live evidence is sampled again before cleanup; it is never a persistent permission.
public struct DevelopmentProcessActivity: Codable, Sendable {
    public let kind: DevelopmentProcessKind
    public let idleSince: Date?
    public let deviceName: String?

    public var blocksCleanup: Bool { kind == .gradleDaemon && idleSince == nil }
    public var label: String {
        switch kind {
        case .gradleDaemon: return idleSince == nil ? "Gradle busy or status unknown" : "Gradle reports idle"
        case .headlessAndroidEmulator: return "Headless emulator · manual stop only"
        }
    }
    public var explanation: String {
        switch kind {
        case .gradleDaemon:
            return idleSince == nil
                ? "No current idle state verified in this daemon's log. Build completion alone cannot authorize cleanup."
                : "This daemon's latest recorded state is idle. Its build cache can be recreated; stopping it makes the next build slower."
        case .headlessAndroidEmulator:
            return "Runs without a window and can outlive the project window. Stop ends this virtual device and any app or test running inside it. Its working folder does not prove that its project is closed."
        }
    }
}

public enum DevelopmentProcessBridge {
    public static func mayRecognize(_ sample: ProcessSample) -> Bool {
        URL(fileURLWithPath: sample.path).lastPathComponent == "java" || isAndroidEmulatorPath(sample.path)
    }

    private static func isAndroidEmulatorPath(_ path: String) -> Bool {
        ["aarch64", "x86_64"].contains { architecture in
            path.hasSuffix("/emulator/qemu/darwin-\(architecture)/qemu-system-\(architecture)-headless")
        }
    }

    public static func activity(from inspection: ProcessInspection) -> DevelopmentProcessActivity? {
        let process = inspection.process
        if URL(fileURLWithPath: process.sample.path).lastPathComponent == "java",
           process.role == "Gradle build daemon" {
            let idle = inspection.gradle?.daemonIdleSince
            return .init(kind: .gradleDaemon,
                         idleSince: idle.flatMap { $0 <= inspection.inspectedAt ? $0 : nil }, deviceName: nil)
        }
        guard isAndroidEmulatorPath(process.sample.path), process.arguments.contains("-no-window"),
              let index = process.arguments.firstIndex(of: "-avd"),
              process.arguments.indices.contains(index + 1) else { return nil }
        let device = process.arguments[index + 1]
        guard !device.isEmpty, !device.hasPrefix("-") else { return nil }
        return .init(kind: .headlessAndroidEmulator, idleSince: nil, deviceName: device)
    }

    /// Includes detached Java daemons even if they have no editor parent or listening port.
    /// Do not cache task state: every scan must see builds that resumed since the last scan.
    public static func applying(to entries: [ProcessEntry], samples: [ProcessSample]) -> [ProcessEntry] {
        let session = ProcessInspectionSession(samples: samples)
        var byIdentity = Dictionary(entries.map { (ProcessIdentity($0.sample), $0) },
                                    uniquingKeysWith: { first, _ in first })
        for sample in samples where mayRecognize(sample) {
            guard let inspection = try? session.read(sample), let status = activity(from: inspection) else { continue }
            let identity = ProcessIdentity(sample)
            let previous = byIdentity[identity]
            let title = status.kind == .gradleDaemon ? "Gradle build daemon"
                : "Android emulator · \(status.deviceName ?? "device")"
            byIdentity[identity] = ProcessEntry(sample: sample, category: previous?.category ?? .other,
                title: title, context: previous?.context ?? sample.project,
                canStop: !sample.path.isEmpty && sample.startSeconds > 0,
                blenderActivity: previous?.blenderActivity, agentActivity: previous?.agentActivity,
                developmentActivity: status)
        }
        return byIdentity.values.sorted {
            if $0.memoryBytes != $1.memoryBytes { return $0.memoryBytes > $1.memoryBytes }
            return $0.id < $1.id
        }
    }

    /// Revalidate daemon state immediately before either manual or automatic idle signals.
    /// Emulator shutdown is a separate user action and can never pass this boundary.
    static func matchesIdleEvidence(_ expected: DevelopmentProcessActivity,
                                    _ current: DevelopmentProcessActivity) -> Bool {
        expected.kind == .gradleDaemon && current.kind == .gradleDaemon &&
            expected.idleSince != nil && expected.idleSince == current.idleSince
    }

    public static func requestIdleStop(_ entry: ProcessEntry, force: Bool = false) -> Int32 {
        if let development = entry.developmentActivity {
            guard development.kind == .gradleDaemon,
                  let inspection = try? ProcessInspection.read(entry.sample),
                  let current = activity(from: inspection),
                  matchesIdleEvidence(development, current) else { return EBUSY }
        }
        return entry.sample.requestIdleStop(force: force)
    }

    /// Manual shutdown uses Android's console command and never sends SIGKILL to the device.
    public static func requestEmulatorStop(_ entry: ProcessEntry) -> Int32 {
        guard entry.canManuallyStopEmulator,
              let inspection = try? ProcessInspection.read(entry.sample),
              let shutdown = EmulatorShutdown.make(from: inspection) else { return EBUSY }
        return shutdown.requestStop(entry.sample)
    }

    /// An explicit user action can stop a verified idle daemon without generic idle thresholds.
    /// Periodic cache/log I/O is expected; automatic cleanup retains its activity thresholds.
    public static func requestGradleStop(_ entry: ProcessEntry) -> Int32 {
        guard entry.canManuallyStopGradle, let expected = entry.developmentActivity,
              let inspection = try? ProcessInspection.read(entry.sample),
              let current = activity(from: inspection), matchesIdleEvidence(expected, current) else { return EBUSY }
        return entry.sample.requestStop()
    }
}

/// A build can start and finish between native samples. A changed idle event
/// resets observed idle even if those samples both happen to have quiet CPU.
public struct DevelopmentIdleTracker: Sendable {
    private var idleEvents: [ProcessIdentity: Date] = [:]
    public init() {}
    public mutating func update(entries: [ProcessEntry]) -> Set<Int32> {
        var next: [ProcessIdentity: Date] = [:]
        var reset: Set<Int32> = []
        for entry in entries where entry.developmentActivity?.kind == .gradleDaemon {
            let identity = ProcessIdentity(entry.sample)
            guard let idle = entry.developmentActivity?.idleSince else { reset.insert(entry.id); continue }
            next[identity] = idle
            if idleEvents[identity] != idle { reset.insert(entry.id) }
        }
        idleEvents = next
        return reset
    }
}

/// Large developer helpers that their host app starts again when it next needs them.
/// Recognition alone never allows a stop: the helper must also be observed idle.
public struct IdleDevelopmentTool: Equatable, Sendable {
    public let name: String
    public let explanation: String

    /// Observed inactivity required before the manual Stop appears.
    public static let minimumIdleSeconds: TimeInterval = 120

    private static let known: [String: IdleDevelopmentTool] = [
        "lldb-rpc-server": .init(name: "Xcode debugger",
            explanation: "Xcode's debugger server. Stopping it ends any debug session it serves; Xcode starts a new one the next time you debug."),
        "SourceKitService": .init(name: "Xcode code intelligence",
            explanation: "Xcode's Swift code intelligence. Xcode restarts it on demand; completions pause briefly while it reloads."),
        "sourcekit-lsp": .init(name: "Swift language server",
            explanation: "The Swift language server used by your editor. The editor restarts it on demand."),
        "clangd": .init(name: "C/C++ language server",
            explanation: "The C/C++ language server used by your editor. The editor restarts it on demand."),
        "XCBBuildService": .init(name: "Xcode build service",
            explanation: "Xcode's build service. Xcode restarts it for the next build; that build may start slower."),
    ]

    public static func recognize(_ sample: ProcessSample) -> IdleDevelopmentTool? {
        known[URL(fileURLWithPath: sample.path).lastPathComponent]
    }
}

extension ProcessEntry {
    public var developmentTool: IdleDevelopmentTool? { IdleDevelopmentTool.recognize(sample) }

    /// A manual Stop for a recognized helper over 500 MB, only after it has stayed idle.
    public func canManuallyStopDevelopmentTool(activity: ProcessActivity?) -> Bool {
        guard developmentTool != nil, developmentActivity == nil, !taskBlocksCleanup, category != .webkit,
              !canManuallyStopLocalhost, memoryBytes > ProcessInventory.highMemoryThresholdBytes,
              sample.pid > 1, sample.startSeconds > 0, !sample.path.isEmpty,
              !sample.path.hasPrefix("/System/"), !sample.path.hasPrefix("/usr/libexec/"),
              sample.footprintBytes != nil, sample.cpuNanoseconds != nil,
              sample.diskReadBytes != nil, sample.diskWrittenBytes != nil,
              let activity, activity.reliable, activity.idleSeconds >= IdleDevelopmentTool.minimumIdleSeconds,
              let cpu = activity.cpuPercent, cpu.isFinite, cpu >= 0, cpu < 1 else { return false }
        return true
    }
}

extension DevelopmentProcessBridge {
    /// The native check refuses the signal if the helper used CPU, disk or memory since this sample.
    public static func requestDevelopmentToolStop(_ entry: ProcessEntry, activity: ProcessActivity?,
                                                  force: Bool = false) -> Int32 {
        guard entry.canManuallyStopDevelopmentTool(activity: activity) else { return EBUSY }
        return entry.sample.requestIdleStop(force: force)
    }
}
