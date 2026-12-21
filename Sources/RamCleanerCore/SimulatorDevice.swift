import Foundation
import Darwin

/// A booted device identified by its live launchd_sim and matching device metadata.
/// Runtime services are display members, never individual termination targets.
public struct SimulatorDevice: Sendable {
    public let id: String
    public let name: String
    public let runtime: String
    public let deviceSetPath: String
    public let root: ProcessSample
    public let memoryBytes: UInt64
    public let processCount: Int

    public var entry: ProcessEntry {
        ProcessEntry(sample: root, category: .other, title: name, context: runtime, canStop: false)
    }

    public static func read(samples: [ProcessSample]) -> [SimulatorDevice] {
        let devices = samples.compactMap { sample -> SimulatorDevice? in
            guard isRoot(sample), let details = try? ProcessInspection.details(sample) else { return nil }
            return identify(details: details)
        }
        return withMemory(devices: devices, samples: samples).sorted {
            if $0.memoryBytes != $1.memoryBytes { return $0.memoryBytes > $1.memoryBytes }
            return $0.id < $1.id
        }
    }

    /// Runtimes live under /Library/Developer/CoreSimulator, or, for downloaded
    /// runtimes on newer macOS, in a cryptex that cryptexd mounts under /var/run.
    private static let runtimeRoots = [
        "/Library/Developer/CoreSimulator/",
        "/private/var/run/com.apple.security.cryptexd/mnt/",
        "/var/run/com.apple.security.cryptexd/mnt/",
    ]

    private static func isRoot(_ sample: ProcessSample) -> Bool {
        sample.isOwnedByCurrentUser && sample.startSeconds > 0 &&
            sample.path.hasSuffix("/launchd_sim") &&
            (sample.path.contains("/CoreSimulator.framework/") ||
             (runtimeRoots.contains { sample.path.hasPrefix($0) } &&
              sample.path.contains(".simruntime/Contents/Resources/RuntimeRoot/sbin/")))
    }

    static func identify(details: ProcessLaunchDetails) -> SimulatorDevice? {
        guard isRoot(details.sample) else { return nil }
        let suffix = "/data/var/run/launchd_bootstrap.plist"
        let paths = details.arguments.filter { $0.hasPrefix("/") && $0.hasSuffix(suffix) }
        guard paths.count == 1, let path = paths.first else { return nil }
        let directory = URL(fileURLWithPath: String(path.dropLast(suffix.count))).standardizedFileURL
        guard let uuid = UUID(uuidString: directory.lastPathComponent),
              let data = try? Data(contentsOf: directory.appendingPathComponent("device.plist")),
              let metadata = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let metadataID = metadata["UDID"] as? String, UUID(uuidString: metadataID) == uuid,
              (metadata["state"] as? Int) == 3, (metadata["isDeleted"] as? Bool) != true,
              let name = metadata["name"] as? String, !name.isEmpty,
              let runtime = metadata["runtime"] as? String,
              runtime.hasPrefix("com.apple.CoreSimulator.SimRuntime.iOS-") else { return nil }
        let version = runtime.dropFirst("com.apple.CoreSimulator.SimRuntime.iOS-".count)
            .replacingOccurrences(of: "-", with: ".")
        return SimulatorDevice(id: uuid.uuidString, name: name, runtime: "iOS \(version)",
            deviceSetPath: directory.deletingLastPathComponent().path, root: details.sample,
            memoryBytes: 0, processCount: 0)
    }

    static func withMemory(devices: [SimulatorDevice], samples: [ProcessSample]) -> [SimulatorDevice] {
        guard !devices.isEmpty else { return [] }
        let byPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let roots = Set(devices.map { $0.root.pid })
        var totals: [Int32: (bytes: UInt64, count: Int)] = [:]
        for sample in samples {
            var cursor: ProcessSample? = sample
            var visited: Set<Int32> = []
            while let current = cursor, visited.insert(current.pid).inserted {
                if roots.contains(current.pid) {
                    let previous = totals[current.pid] ?? (0, 0)
                    let (sum, overflow) = previous.bytes.addingReportingOverflow(sample.footprintBytes ?? sample.residentBytes)
                    totals[current.pid] = (overflow ? .max : sum, previous.count + 1)
                    break
                }
                cursor = current.parentPID > 1 ? byPID[current.parentPID] : nil
            }
        }
        return devices.map { device in
            let total = totals[device.root.pid] ?? (0, 0)
            return SimulatorDevice(id: device.id, name: device.name, runtime: device.runtime,
                deviceSetPath: device.deviceSetPath, root: device.root,
                memoryBytes: total.0, processCount: total.1)
        }
    }

    var shutdownArguments: [String] { ["simctl", "--set", deviceSetPath, "shutdown", id] }

    /// Run off the main thread. Revalidate the boot and target one device through Apple's tool.
    public func requestShutdown() -> Int32 {
        guard let details = try? ProcessInspection.details(root), let current = Self.identify(details: details),
              current.id == id, current.deviceSetPath == deviceSetPath,
              root.terminationStatus() == 0 else { return EBUSY }
        let executable = URL(fileURLWithPath: "/usr/bin/xcrun")
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return ENOENT }
        return BoundedCommand.run(executable: executable, arguments: shutdownArguments, timeout: 20).status
    }
}
