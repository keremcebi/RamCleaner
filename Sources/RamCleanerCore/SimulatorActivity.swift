import CMemory
import Foundation

/// Whether a booted simulator is being used, judged from what its apps and screen are doing.
public struct SimulatorActivity: Sendable, Equatable {
    public enum State: Sendable, Equatable {
        case learning, inUse
        /// Busy, but nobody and no tool has interacted with it for a while, e.g. an app left animating.
        case unattended
        case idle
    }
    public let state: State
    /// Time since the last observed activity; a lower bound when none was ever observed.
    public let idleSeconds: TimeInterval
    /// Time since the last observed interaction; a lower bound when none was ever observed.
    public let unattendedSeconds: TimeInterval
    /// CPU of apps installed on the device. iOS background services are excluded: they are busy even when unused.
    public let appCPUPercent: Double
    /// GPU time spent drawing the device's screen; nil when this Mac does not report it.
    public let gpuPercent: Double?
    public let reason: String

    /// Simulators unused this long are shut down without asking.
    public static let autoShutdownSeconds: TimeInterval = 10 * 60

    /// Interaction is required to be absent too: an attached `flutter run` or UI test session can sit
    /// still for a long time, and shutting down would end it. Only observed time counts.
    public var canAutoShutDown: Bool {
        state == .idle && idleSeconds >= Self.autoShutdownSeconds && unattendedSeconds >= Self.autoShutdownSeconds
    }

    /// What automatic shutdown will do with an idle device; nil for the other states, which it never touches.
    public var autoShutdownNote: String? {
        guard state == .idle else { return nil }
        return idleSeconds >= Self.autoShutdownSeconds && !canAutoShutDown ? "kept on for now"
            : "auto shutdown at \(Int(Self.autoShutdownSeconds / 60))m"
    }

    public var label: String {
        switch state {
        case .learning: return "Checking activity…"
        case .inUse: return "In use · \(reason)"
        case .unattended: return "Running unattended ~\(Int(unattendedSeconds / 60))m · \(reason)"
        case .idle: return "Idle ~\(Int(idleSeconds / 60))m"
        }
    }

    /// A plain statement of the evidence for Claude.
    public var summary: String {
        switch state {
        case .learning: return "RamCleaner is still checking whether it is in use."
        case .inUse: return "In use now: \(reason)."
        case .unattended:
            return "Busy (\(reason)), but no interaction seen for \(Int(unattendedSeconds / 60)) minutes: no app launch, "
                + "UI test, flutter run, debugger or Simulator window in front. It may be a long task or an animation left running."
        case .idle: return "Idle: no app activity, screen updates or debugging seen for \(Int(idleSeconds / 60)) minutes."
        }
    }
}

/// Tracks each booted simulator between scans.
///
/// Memory is not a signal: macOS compresses and restores a simulator's pages whether or not it is used.
/// Total CPU is not one either, because iOS services do bursts of background work on an unused device.
public struct SimulatorActivityTracker: Sendable {
    /// Rates are averaged over at least this long, so one-second scans do not judge single frames.
    static let windowSeconds: TimeInterval = 4
    /// Scans further apart than this (for example across sleep) say nothing about the time between.
    static let maximumGapSeconds: TimeInterval = 30
    /// Activity this recent still counts as in use; also the shortest observation that can end in "idle".
    static let recentSeconds: TimeInterval = 60
    /// Without interaction for this long, a busy device is reported as unattended.
    static let unattendedSeconds: TimeInterval = 10 * 60
    static let activeAppCPUPercent = 5.0
    static let activeGPUPercent = 1.0
    static let activeRenderCPUPercent = 5.0
    /// An unused home screen redraws briefly when iOS refreshes widgets, so one busy window is not use.
    static let drawingWindows = 2
    /// Render services start together with their device's launchd_sim.
    static let bootMatchSeconds: Int64 = 10

    private struct Counters: Sendable {
        var apps: [ProcessIdentity: (cpu: Double, name: String)] = [:]
        var render: [ProcessIdentity: (cpu: Double, gpu: Double?)] = [:]
    }
    private struct Observation: Sendable {
        let firstSeen: TimeInterval
        var windowStart: TimeInterval
        var counters: Counters
        var lastScan: TimeInterval
        var lastActive: TimeInterval?
        var lastInteraction: TimeInterval
        var launchedApps: Set<ProcessIdentity>
        var drawingWindows = 0
        var appCPU = 0.0
        var gpu: Double?
        var reason = ""
    }
    private var observations: [ProcessIdentity: Observation] = [:]
    public init() {}

    /// Services outside the device's process tree that draw simulator screens.
    public static func isRenderService(_ sample: ProcessSample) -> Bool {
        sample.path.contains("/CoreSimulator.framework/") &&
            (sample.path.hasSuffix("/SimRenderServer") || sample.path.hasSuffix("/SimMetalHost"))
    }

    /// GPU nanoseconds by PID for the render services, or nil when unavailable.
    public static func readGPU(samples: [ProcessSample]) -> [Int32: UInt64]? {
        let pids = samples.filter(isRenderService).map(\.pid)
        guard !pids.isEmpty else { return nil }
        var values = [UInt64](repeating: 0, count: pids.count)
        guard rc_read_gpu_nanoseconds(pids, pids.count, &values) != 0 else { return nil }
        return Dictionary(zip(pids, values), uniquingKeysWith: { first, _ in first })
    }

    /// Returns activity by device ID. `simulatorAppInFront` keeps every device in use while its window is active.
    public mutating func update(devices: [SimulatorDevice], samples: [ProcessSample], gpuNanoseconds: [Int32: UInt64]?,
                                simulatorAppInFront: Bool, now: TimeInterval) -> [String: SimulatorActivity] {
        let byPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let render = samples.filter(Self.isRenderService)
        var next: [ProcessIdentity: Observation] = [:]
        var result: [String: SimulatorActivity] = [:]
        for device in devices {
            let key = ProcessIdentity(device.root)
            // The path names the device, so this also finds apps that a debugger started outside its process tree.
            let apps = samples.filter { $0.path.contains("/\(device.id)/data/Containers/Bundle/Application/") }
            var counters = Counters()
            for app in apps {
                counters.apps[ProcessIdentity(app)] = (Double(app.cpuNanoseconds ?? 0),
                                                       URL(fileURLWithPath: app.path).lastPathComponent)
            }
            for service in render where Self.draws(service, for: device, among: devices) {
                counters.render[ProcessIdentity(service)] =
                    (Double(service.cpuNanoseconds ?? 0), gpuNanoseconds?[service.pid].map { Double($0) })
            }

            let launched = Set(apps.filter { !$0.path.contains("/PlugIns/") }.map(ProcessIdentity.init))
            var current: Observation
            if let previous = observations[key], now >= previous.lastScan,
               now - previous.lastScan <= Self.maximumGapSeconds {
                current = previous
                if now - current.windowStart >= Self.windowSeconds { Self.closeWindow(&current, counters, now: now) }
            } else {
                current = Observation(firstSeen: now, windowStart: now, counters: counters, lastScan: now,
                                      lastInteraction: now, launchedApps: launched)
            }
            current.lastScan = now
            // A paused app uses no CPU and draws nothing, but shutting down would end the session.
            let debugged = apps.contains { byPID[$0.parentPID]?.path.hasSuffix("/debugserver") == true }
            if debugged || simulatorAppInFront {
                current.lastActive = now
                current.reason = debugged ? "debugger attached" : "Simulator window in front"
            }
            let driven = Self.isDrivenByTool(device, apps: apps, samples: samples)
            if debugged || simulatorAppInFront || driven || !launched.isSubset(of: current.launchedApps) {
                current.lastInteraction = now
            }
            current.launchedApps = launched
            next[key] = current

            let idle = now - (current.lastActive ?? current.firstSeen)
            let unattended = now - current.lastInteraction
            let state: SimulatorActivity.State = idle >= Self.recentSeconds ? .idle
                : current.lastActive == nil ? .learning : unattended >= Self.unattendedSeconds ? .unattended : .inUse
            result[device.id] = SimulatorActivity(state: state, idleSeconds: idle, unattendedSeconds: unattended,
                                                  appCPUPercent: current.appCPU, gpuPercent: current.gpu, reason: current.reason)
        }
        observations = next // Forgets devices that shut down.
        return result
    }

    /// UI test sessions run testmanagerd inside the device or a "-Runner" app on it; idb keeps a companion running.
    /// `flutter run` streams the device's log (`simctl spawn <id> log stream`) for as long as it is attached.
    /// Short-lived simctl commands are not used: tools also run them just to list devices.
    private static func isDrivenByTool(_ device: SimulatorDevice, apps: [ProcessSample], samples: [ProcessSample]) -> Bool {
        apps.contains { $0.path.hasSuffix("-Runner") } || samples.contains {
            ($0.parentPID == device.root.pid && ($0.path.hasSuffix("/testmanagerd") || $0.path.hasSuffix("/usr/bin/log")))
                || $0.path.hasSuffix("/idb_companion")
        }
    }

    /// Matches a render service to devices booted at the same moment. One that matches none counts for all,
    /// so an uncertain match can only make a device look busier, never idle.
    private static func draws(_ service: ProcessSample, for device: SimulatorDevice, among devices: [SimulatorDevice]) -> Bool {
        let matches = { (other: SimulatorDevice) in
            abs(Int64(clamping: service.startSeconds) - Int64(clamping: other.root.startSeconds)) <= bootMatchSeconds
        }
        return matches(device) || !devices.contains(where: matches)
    }

    private static func closeWindow(_ observation: inout Observation, _ counters: Counters, now: TimeInterval) {
        let elapsed = (now - observation.windowStart) * 1_000_000_000
        let old = observation.counters
        func percent(_ value: Double, since previous: Double) -> Double { max(0, value - previous) / elapsed * 100 }

        // A process seen for the first time spent all its CPU inside this window.
        let apps = counters.apps.map { (name: $1.name, cpu: percent($1.cpu, since: old.apps[$0]?.cpu ?? 0)) }
        observation.appCPU = apps.reduce(0) { $0 + $1.cpu }
        var renderCPU = 0.0
        var gpu: Double?
        for (identity, value) in counters.render {
            guard let before = old.render[identity] else { continue }
            renderCPU += percent(value.cpu, since: before.cpu)
            if let time = value.gpu, let oldTime = before.gpu { gpu = (gpu ?? 0) + percent(time, since: oldTime) }
        }
        observation.gpu = gpu
        observation.windowStart = now
        observation.counters = counters

        var evidence: [String] = []
        if observation.appCPU >= activeAppCPUPercent, let busiest = apps.max(by: { $0.cpu < $1.cpu }) {
            evidence.append("\(busiest.name) \(Int(observation.appCPU.rounded()))% CPU")
        }
        let drawing = (gpu ?? 0) >= activeGPUPercent || renderCPU >= activeRenderCPUPercent
        observation.drawingWindows = drawing ? observation.drawingWindows + 1 : 0
        if observation.drawingWindows >= drawingWindows { evidence.append("screen updating") }
        guard !evidence.isEmpty else { return }
        observation.lastActive = now
        observation.reason = evidence.joined(separator: ", ")
    }
}
