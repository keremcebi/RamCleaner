import Foundation

/// A reused PID starts a separate process in history and in the breakdown.
public struct ProcessMemoryIdentity: Hashable, Sendable {
    public let pid: Int32
    public let startSeconds: UInt64
    public let startMicroseconds: UInt64

    public init(_ sample: ProcessSample) {
        pid = sample.pid
        startSeconds = sample.startSeconds
        startMicroseconds = sample.startMicroseconds
    }
}

public struct ProcessMemoryUsage: Sendable {
    public let identity: ProcessMemoryIdentity
    public let bytes: UInt64
    public let kind: ProcessMemorySegment.Kind
}

public struct ProcessMemoryFrame: Sendable {
    public let time: TimeInterval
    public let processes: [ProcessMemoryUsage]
    public var totalBytes: Double { processes.reduce(0) { $0 + Double($1.bytes) } }

    /// Sum families before applying any display limit or memory threshold.
    public var segments: [ProcessMemorySegment] {
        Dictionary(grouping: processes, by: \.kind).map { kind, members in
            ProcessMemorySegment(kind: kind, members: members)
        }.sorted { $0.kind.stackKey < $1.kind.stackKey }
    }
}

public struct ProcessMemorySegment: Sendable {
    public enum Kind: Hashable, Sendable {
        case aiAgents, youTubeMusic, vscode, simulators, developmentTools, widgets, macOS, sharedWebKit, systemServices
        case app(id: String, name: String)
        case developmentProject(path: String)
        case process(ProcessMemoryIdentity)
        case other

        public var title: String {
            switch self {
            case .aiAgents: return "AI agents"
            case .youTubeMusic: return "YouTube Music"
            case .vscode: return "VS Code"
            case .simulators: return "iOS Simulators"
            case .developmentTools: return "Development tools"
            case .developmentProject(let path): return "Dev · " + URL(fileURLWithPath: path).lastPathComponent
            case .widgets: return "Widgets & desktop"
            case .macOS: return "macOS background"
            case .systemServices: return "System services"
            case .sharedWebKit: return "Shared WebKit"
            case .app(_, let name): return name
            case .process: return "Unattributed process"
            case .other: return "Other apps / Unattributed"
            }
        }

        /// Fixed relative order and color identity, independent of current memory or app PID.
        public var stackKey: String {
            switch self {
            case .aiAgents: return "00-ai"
            case .vscode: return "01-vscode"
            case .simulators: return "02-simulators"
            case .youTubeMusic: return "03-music"
            case .app(let id, _): return "04-app-" + id
            case .developmentTools: return "05-development"
            case .developmentProject(let path): return "05-development-" + path
            case .widgets: return "06-widgets"
            case .macOS: return "07-macos"
            case .systemServices: return "07-system-services"
            case .sharedWebKit: return "08-webkit"
            case .process(let id): return "09-process-\(id.pid)-\(id.startSeconds)-\(id.startMicroseconds)"
            case .other: return "10-other"
            }
        }

        fileprivate var alwaysVisible: Bool {
            self == .aiAgents || self == .youTubeMusic || self == .vscode || self == .simulators || self == .systemServices
        }
    }

    public let kind: Kind
    public let members: [ProcessMemoryUsage]
    public var bytes: UInt64 { members.reduce(0) { $0 + $1.bytes } }
    public var processCount: Int { members.count }
    public var identity: ProcessMemoryIdentity? {
        if case .process(let identity) = kind { return identity }
        return nil
    }
}

public struct ProcessMemoryBar: Sendable {
    public let time: TimeInterval
    public let sampleTime: TimeInterval
    public let segments: [ProcessMemorySegment]
    public var totalBytes: Double { segments.reduce(0) { $0 + Double($1.bytes) } }
}

/// One observation per second, plus the preceding measurement to fill the leading gap.
public struct ProcessMemoryHistory: Sendable {
    public static let duration: TimeInterval = 120
    public static let maximumVisibleGroups = 7 // Plus the combined Other segment.
    public private(set) var frames: [ProcessMemoryFrame] = []
    public private(set) var names: [ProcessMemoryIdentity: String] = [:]
    private var visibleKinds: Set<ProcessMemorySegment.Kind> = []

    public init() {}

    public mutating func record(samples: [ProcessSample], apps: [AppIdentity] = [], now: TimeInterval) {
        guard now.isFinite else { return }
        if let last = frames.last, now < last.time {
            frames.removeAll(keepingCapacity: true)
            names.removeAll(keepingCapacity: true)
            visibleKinds.removeAll(keepingCapacity: true)
        }
        prune(now: now)
        let uniqueSamples = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first }).values
        let kinds = MemoryWorkloadGrouping.kinds(samples: uniqueSamples.filter(\.isOwnedByCurrentUser), apps: apps)
        let processes = uniqueSamples.map { sample -> ProcessMemoryUsage in
            let identity = ProcessMemoryIdentity(sample)
            let executable = sample.path.split(separator: "/").last.map(String.init) ?? sample.name
            names[identity] = executable.isEmpty ? sample.name : executable
            return ProcessMemoryUsage(identity: identity, bytes: sample.footprintBytes ?? sample.residentBytes,
                                      kind: sample.isOwnedByCurrentUser ? (kinds[sample.pid] ?? .process(identity)) : .systemServices)
        }.sorted {
            if $0.identity.pid != $1.identity.pid { return $0.identity.pid < $1.identity.pid }
            if $0.identity.startSeconds != $1.identity.startSeconds {
                return $0.identity.startSeconds < $1.identity.startSeconds
            }
            return $0.identity.startMicroseconds < $1.identity.startMicroseconds
        }
        let frame = ProcessMemoryFrame(time: now, processes: processes)
        if let last = frames.last, floor(last.time) == floor(now) {
            frames[frames.count - 1] = frame
        } else {
            frames.append(frame)
        }
        if frames.count > 121 { frames.removeFirst(frames.count - 121) }
        refreshVisibleKinds()
        pruneNames()
    }

    public mutating func prune(now: TimeInterval) {
        guard now.isFinite else { return }
        let firstInWindow = frames.firstIndex { $0.time > now - Self.duration } ?? frames.count
        let removeCount = max(0, firstInWindow - 1)
        if removeCount > 0 { frames.removeFirst(removeCount) }
        refreshVisibleKinds()
        pruneNames()
    }

    private mutating func pruneNames() {
        let retained = Set(frames.flatMap { $0.processes.map(\.identity) })
        names = names.filter { retained.contains($0.key) }
    }

    private mutating func refreshVisibleKinds() {
        var peaks: [ProcessMemorySegment.Kind: UInt64] = [:]
        for frame in frames {
            for segment in frame.segments where segment.bytes > 0 {
                peaks[segment.kind] = max(peaks[segment.kind] ?? 0, segment.bytes)
            }
        }
        // Keep admitted groups until they leave the retained window; do not shuffle on every refresh.
        visibleKinds = visibleKinds.filter { peaks[$0] != nil }
        let candidates = peaks.keys.filter { $0.alwaysVisible || peaks[$0, default: 0] >= 100 * 1_048_576 }.sorted {
            if $0.alwaysVisible != $1.alwaysVisible { return $0.alwaysVisible }
            if peaks[$0] != peaks[$1] { return peaks[$0, default: 0] > peaks[$1, default: 0] }
            return $0.stackKey < $1.stackKey
        }
        for kind in candidates where !visibleKinds.contains(kind) {
            if visibleKinds.count >= Self.maximumVisibleGroups {
                // Make room for explicitly named core workloads when one starts later.
                guard kind.alwaysVisible,
                      let displaced = visibleKinds.filter({ !$0.alwaysVisible }).sorted(by: {
                          if peaks[$0] != peaks[$1] { return peaks[$0, default: 0] < peaks[$1, default: 0] }
                          return $0.stackKey > $1.stackKey
                      }).first else { continue }
                visibleKinds.remove(displaced)
            }
            visibleKinds.insert(kind)
        }
    }

    /// Fill each second with the latest observation, preserving its measurement time and members.
    public func bars(now: TimeInterval) -> [ProcessMemoryBar] {
        guard now.isFinite else { return [] }
        var result: [ProcessMemoryBar] = []
        var index = -1
        var segments: [ProcessMemorySegment] = []
        for offset in 0..<120 {
            let time = floor(now) - 119 + Double(offset)
            var changed = false
            while index + 1 < frames.count, frames[index + 1].time <= now,
                  floor(frames[index + 1].time) <= time {
                index += 1
                changed = true
            }
            guard index >= 0 else { continue }
            if changed {
                let groups = frames[index].segments
                segments = groups.filter { visibleKinds.contains($0.kind) }
                let other = groups.filter { !visibleKinds.contains($0.kind) }.flatMap(\.members)
                if !other.isEmpty { segments.append(ProcessMemorySegment(kind: .other, members: other)) }
                segments.sort { $0.kind.stackKey < $1.kind.stackKey }
            }
            result.append(ProcessMemoryBar(time: time, sampleTime: frames[index].time, segments: segments))
        }
        return result
    }
}
