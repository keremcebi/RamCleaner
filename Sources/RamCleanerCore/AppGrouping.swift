import Foundation

public struct AppIdentity: Sendable {
    public let pid: Int32
    public let name: String
    public let bundlePath: String
    public let bundleIdentifier: String?

    public init(pid: Int32, name: String, bundlePath: String, bundleIdentifier: String?) {
        self.pid = pid; self.name = name; self.bundlePath = bundlePath
        self.bundleIdentifier = bundleIdentifier
    }
}

public struct AppUsage: Identifiable, Sendable {
    public var id: Int32 { app.pid }
    public let app: AppIdentity
    public let residentBytes: UInt64
    public let processCount: Int
    public let processIDs: [Int32]
    public let mainProcess: ProcessSample?
}

public enum AppGrouping {
    /// Assign every process at most once. Bundle ownership covers helpers reparented to launchd.
    public static func group(apps: [AppIdentity], processes: [ProcessSample]) -> [AppUsage] {
        let roots = Dictionary(apps.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let byPID = Dictionary(processes.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let paths = apps.filter { !$0.bundlePath.isEmpty }.sorted { $0.bundlePath.count > $1.bundlePath.count }
        var totals: [Int32: (bytes: UInt64, pids: [Int32])] = [:]
        for process in processes {
            var owner = roots[process.pid]
            if owner == nil {
                owner = paths.first { process.path.hasPrefix($0.bundlePath + "/") }
            }
            if owner == nil {
                var parent = process.parentPID
                var visited: Set<Int32> = [process.pid]
                while parent > 1, visited.insert(parent).inserted {
                    if let app = roots[parent] { owner = app; break }
                    guard let ancestor = byPID[parent] else { break }
                    parent = ancestor.parentPID
                }
            }
            guard let owner else { continue }
            totals[owner.pid, default: (0, [])].bytes += process.residentBytes
            totals[owner.pid, default: (0, [])].pids.append(process.pid)
        }
        return apps.compactMap { app in
            guard let total = totals[app.pid] else { return nil }
            return AppUsage(app: app, residentBytes: total.bytes, processCount: total.pids.count,
                            processIDs: total.pids, mainProcess: byPID[app.pid])
        }.sorted {
            $0.residentBytes == $1.residentBytes ? $0.app.name < $1.app.name : $0.residentBytes > $1.residentBytes
        }
    }

    /// WebKit XPC services may be shared by Safari and other apps; do not guess their owner.
    public static func unattributedWebKit(processes: [ProcessSample], groups: [AppUsage]) -> [ProcessSample] {
        let assigned = Set(groups.flatMap(\.processIDs))
        return processes.filter { !assigned.contains($0.pid) && $0.path.contains("/WebKit.framework/") }
    }
}
