import Foundation
import CMemory
import Darwin

public enum MemoryPressure: String, Codable, Sendable {
    case normal, warning, critical, unknown

    public init(kernelValue: Int32) {
        switch kernelValue {
        case 1: self = .normal
        case 2: self = .warning
        case 4: self = .critical
        default: self = .unknown
        }
    }

    public var title: String {
        switch self {
        case .normal: return "Memory is healthy"
        case .warning: return "Memory is under pressure"
        case .critical: return "Memory pressure is high"
        case .unknown: return "Pressure unavailable"
        }
    }
}

public struct MemorySnapshot: Codable, Sendable {
    public let date: Date
    public let total: UInt64
    public let used: UInt64
    public let compressed: UInt64
    public let wired: UInt64
    public let cached: UInt64
    public let swapUsed: UInt64?
    public let pressure: MemoryPressure
    // Optional so archived snapshots from before system breakdowns remain readable.
    public var anonymous: UInt64? = nil
    public var free: UInt64? = nil
    public var bootReserved: UInt64? = nil
    // Boot allocations do not change during this boot. Avoid scanning kernel zones every refresh.
    private static let sampledBootReserved: UInt64? = {
        var bytes: UInt64 = 0
        return rc_read_boot_reserved(&bytes) != 0 ? bytes : nil
    }()
    public var fractionUsed: Double { total == 0 ? 0 : min(1, Double(used) / Double(total)) }
    public var accounting: SystemMemoryAccounting? {
        anonymous.flatMap { SystemMemoryAccounting(used: used, anonymous: $0, wired: wired, compressed: compressed, bootReserved: bootReserved) }
    }

    public static func read() -> MemorySnapshot? {
        var value = rc_memory()
        guard rc_read_memory(&value) != 0 else { return nil }
        return MemorySnapshot(
            date: Date(), total: value.total, used: value.used, compressed: value.compressed,
            wired: value.wired, cached: value.cached,
            swapUsed: value.swap_available != 0 ? value.swap_used : nil,
            pressure: MemoryPressure(kernelValue: value.pressure), anonymous: value.anonymous, free: value.free,
            bootReserved: sampledBootReserved
        )
    }
}

/// Global physical categories from one VM reading, never added to process footprints.
public struct SystemMemoryAccounting: Codable, Sendable {
    public let anonymous: UInt64
    public let wired: UInt64
    public let compressed: UInt64
    public let bootReserved: UInt64?
    public let otherPhysical: UInt64
    public let counterExcess: UInt64

    public init?(used: UInt64, anonymous: UInt64, wired: UInt64, compressed: UInt64, bootReserved: UInt64? = nil) {
        let (first, overflow1) = anonymous.addingReportingOverflow(wired)
        let (second, overflow2) = first.addingReportingOverflow(compressed)
        let (measured, overflow3) = second.addingReportingOverflow(bootReserved ?? 0)
        guard !overflow1, !overflow2, !overflow3 else { return nil }
        self.anonymous = anonymous
        self.wired = wired
        self.compressed = compressed
        self.bootReserved = bootReserved
        otherPhysical = used >= measured ? used - measured : 0
        counterExcess = measured > used ? measured - used : 0
    }

    public var differenceTitle: String { counterExcess > 0 ? "Counter difference*" : "Other physical*" }
    public var differenceText: String {
        counterExcess > 0 ? "−" + MemoryFormatting.bytes(counterExcess) : MemoryFormatting.bytes(otherPhysical)
    }
    public static let explanation = "Anonymous, wired and compressed RAM come from system-wide VM counters, including all users. Anonymous excludes reusable purgeable pages. Boot reserved is memory allocated before kernel startup, measured with mach_memory_info and sampled once per launch. Other physical is the calculated difference between used RAM and the available measured categories; macOS does not expose its complete ownership. A negative counter difference means the counters exceeded the used estimate. Process footprints use different accounting and must not be added to these values."
}

public struct ProcessMemoryReading: Sendable {
    public let samples: [ProcessSample]
    public let listedCount: Int
    public let unreadableCount: Int
    public var userSamples: [ProcessSample] { samples.filter(\.isOwnedByCurrentUser) }
    public var systemSamples: [ProcessSample] { samples.filter { !$0.isOwnedByCurrentUser } }
    public var footprintFallbackCount: Int { samples.filter { $0.footprintBytes == nil }.count }
}

public struct ProcessSample: Codable, Sendable, Equatable {
    public let pid: Int32
    public let parentPID: Int32
    public let resourceCoalitionID: UInt64?
    public let residentBytes: UInt64
    public let footprintBytes: UInt64?
    public let name: String
    public let path: String
    public let startSeconds: UInt64
    public let startMicroseconds: UInt64
    public let listeningPorts: [UInt16]
    public let portsTruncated: Bool
    public let project: String
    public let workingDirectory: String?
    public let cpuNanoseconds: UInt64?
    public let diskReadBytes: UInt64?
    public let diskWrittenBytes: UInt64?
    public let ownerUID: UInt32?
    public var isOwnedByCurrentUser: Bool { ownerUID.map { $0 == getuid() } ?? true }

    public init(pid: Int32, parentPID: Int32, residentBytes: UInt64, name: String, path: String,
                startSeconds: UInt64 = 0, startMicroseconds: UInt64 = 0,
                listeningPorts: [UInt16] = [], portsTruncated: Bool = false, project: String = "",
                footprintBytes: UInt64? = nil, cpuNanoseconds: UInt64? = nil,
                diskReadBytes: UInt64? = nil, diskWrittenBytes: UInt64? = nil,
                resourceCoalitionID: UInt64? = nil, workingDirectory: String? = nil, ownerUID: UInt32? = nil) {
        self.pid = pid; self.parentPID = parentPID; self.residentBytes = residentBytes
        self.resourceCoalitionID = resourceCoalitionID
        self.name = name; self.path = path
        self.startSeconds = startSeconds; self.startMicroseconds = startMicroseconds
        self.listeningPorts = listeningPorts; self.portsTruncated = portsTruncated; self.project = project
        self.workingDirectory = workingDirectory
        self.footprintBytes = footprintBytes
        self.cpuNanoseconds = cpuNanoseconds
        self.diskReadBytes = diskReadBytes
        self.diskWrittenBytes = diskWrittenBytes
        self.ownerUID = ownerUID
    }

    public static func readAll() -> [ProcessSample]? {
        var count = 0
        guard let values = rc_read_processes(&count) else { return nil }
        defer { rc_free_processes(values) }
        return decode(values, count: count)
    }

    public static func readMemoryProcesses() -> ProcessMemoryReading? {
        var count = 0
        var coverage = rc_process_coverage()
        guard let values = rc_read_memory_processes(&count, &coverage) else { return nil }
        defer { rc_free_processes(values) }
        return ProcessMemoryReading(samples: decode(values, count: count),
                                    listedCount: coverage.listed, unreadableCount: coverage.unreadable)
    }

    private static func decode(_ values: UnsafeMutablePointer<rc_process>, count: Int) -> [ProcessSample] {
        return (0..<count).map { index in
            var value = values[index]
            let name = withUnsafePointer(to: &value.name) {
                $0.withMemoryRebound(to: CChar.self, capacity: 64) { String(cString: $0) }
            }
            let path = withUnsafePointer(to: &value.path) {
                $0.withMemoryRebound(to: CChar.self, capacity: 4096) { String(cString: $0) }
            }
            let project = withUnsafePointer(to: &value.project) {
                $0.withMemoryRebound(to: CChar.self, capacity: 128) { String(cString: $0) }
            }
            let cwd = withUnsafePointer(to: &value.working_directory) {
                $0.withMemoryRebound(to: CChar.self, capacity: 4096) { String(cString: $0) }
            }
            let ports = withUnsafePointer(to: &value.ports) {
                $0.withMemoryRebound(to: UInt16.self, capacity: 16) { Array(UnsafeBufferPointer(start: $0, count: Int(value.port_count))) }
            }.sorted()
            return ProcessSample(pid: value.pid, parentPID: value.parent_pid,
                                 residentBytes: value.resident_bytes, name: name, path: path,
                                 startSeconds: value.start_seconds, startMicroseconds: value.start_microseconds,
                                 listeningPorts: ports, portsTruncated: value.ports_truncated != 0, project: project,
                                 footprintBytes: value.footprint_available != 0 ? value.footprint_bytes : nil,
                                 cpuNanoseconds: value.activity_available != 0 ? value.cpu_nanoseconds : nil,
                                 diskReadBytes: value.activity_available != 0 ? value.disk_read_bytes : nil,
                                 diskWrittenBytes: value.activity_available != 0 ? value.disk_written_bytes : nil,
                                 resourceCoalitionID: value.resource_coalition_id == 0 ? nil : value.resource_coalition_id,
                                 workingDirectory: cwd.isEmpty ? nil : cwd, ownerUID: value.owner_uid)
        }
    }

    /// Stops exactly this sampled process; a changed/reused PID is rejected.
    public func requestStop(force: Bool = false) -> Int32 {
        path.withCString { rc_stop_process(pid, startSeconds, startMicroseconds, $0, force ? 1 : 0) }
    }

    /// Requires this exact process to still own a sampled local listening port.
    public func requestLocalhostStop(force: Bool = false) -> Int32 {
        listeningPorts.withUnsafeBufferPointer { ports in
            path.withCString {
                rc_stop_localhost_process(pid, startSeconds, startMicroseconds, $0,
                                          ports.baseAddress, ports.count, force ? 1 : 0)
            }
        }
    }

    /// Checks this exact process without sending a signal, including whether it is a zombie.
    public func terminationStatus() -> Int32 {
        path.withCString { rc_check_process(pid, startSeconds, startMicroseconds, $0) }
    }

    public func requestIdleStop(force: Bool = false) -> Int32 {
        guard let cpu = cpuNanoseconds, let read = diskReadBytes,
              let written = diskWrittenBytes, let footprint = footprintBytes else { return EBUSY }
        return path.withCString {
            rc_stop_idle_process(pid, startSeconds, startMicroseconds, $0, force ? 1 : 0,
                                 cpu, read, written, footprint)
        }
    }
}

public enum MemoryFormatting {
    public static func bytes(_ value: UInt64) -> String {
        let gib = Double(value) / 1_073_741_824
        if gib >= 1 { return String(format: "%.2f GB", gib) }
        return String(format: "%.1f MB", Double(value) / 1_048_576)
    }
}

/// Physical footprint includes charged compressed memory, unlike resident size alone.
public struct OwnMemoryUsage: Codable, Sendable {
    public let residentBytes: UInt64
    public let footprintBytes: UInt64

    public static func read() -> OwnMemoryUsage? {
        var value = rc_self_usage()
        guard rc_read_self_usage(&value) != 0 else { return nil }
        return OwnMemoryUsage(residentBytes: value.resident, footprintBytes: value.footprint)
    }

    public static func releaseUnusedAllocations() { rc_release_unused_allocations() }
}
