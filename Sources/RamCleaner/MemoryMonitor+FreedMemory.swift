import Foundation
import RamCleanerCore

/// Measures how much memory stopping AI chats actually freed.
extension MemoryMonitor {
    /// How long to let stopped chats exit before each measurement of what they still use.
    static let freedSettleSeconds: TimeInterval = 3
    static let freedMeasureRounds = 3

    /// Identifies a chat host by PID and start time, so a reused PID is a different host.
    static func agentHostKey(_ host: AgentHostSummary) -> String {
        "\(host.sample.pid):\(host.sample.startSeconds):\(host.sample.startMicroseconds)"
    }

    static func saturatingSum<S: Sequence>(_ values: S) -> UInt64 where S.Element == UInt64 {
        values.reduce(UInt64(0)) { total, bytes in
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            return overflow ? .max : sum
        }
    }

    /// A host's processes as they are now, so they can be measured again after a stop.
    func hostMembers(_ host: AgentHostSummary) -> Set<ProcessIdentity> {
        let pids = Set(host.memberPIDs.isEmpty ? [host.sample.pid] : host.memberPIDs)
        return Set(processes.filter { pids.contains($0.id) }.map { ProcessIdentity($0.sample) })
    }

    /// Memory a stopped host still uses: its current total while it is still a chat host,
    /// otherwise what its original processes (same PID and start time) still use.
    private func remainingFootprint(hostKey: String, members: Set<ProcessIdentity>) -> UInt64 {
        if let host = agentHosts.first(where: { Self.agentHostKey($0) == hostKey }) { return host.footprintBytes }
        return Self.saturatingSum(processes.filter { members.contains(ProcessIdentity($0.sample)) }.map(\.memoryBytes))
    }

    /// Waits for a process scan that started after `uptime`. False if none arrives within `timeout` or the scan failed.
    private func waitForProcessScan(after uptime: TimeInterval, timeout: TimeInterval) async -> Bool {
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        refresh()
        while ProcessInfo.processInfo.systemUptime < deadline {
            if let sampled = lastProcessSampleUptime, sampled > uptime { return !processReadFailed }
            try? await Task.sleep(for: .milliseconds(200))
        }
        return false
    }

    /// Memory actually freed by stopping: each host's memory before the stop minus what it uses now.
    /// Measures again while hosts are still exiting; nil if the processes could not be read.
    func measureFreedMemory(before: [String: UInt64], members: [String: Set<ProcessIdentity>]) async -> UInt64? {
        var remaining: [String: UInt64]?
        for _ in 0..<Self.freedMeasureRounds {
            try? await Task.sleep(for: .seconds(Self.freedSettleSeconds))
            let requested = ProcessInfo.processInfo.systemUptime
            guard await waitForProcessScan(after: requested, timeout: 10) else { return nil }
            let current = Dictionary(uniqueKeysWithValues: before.keys.map {
                ($0, remainingFootprint(hostKey: $0, members: members[$0] ?? []))
            })
            let previous = remaining
            remaining = current
            // Stop once everything has exited or memory stopped dropping.
            let total = Self.saturatingSum(current.values)
            if total == 0 { break }
            if let previous, total >= Self.saturatingSum(previous.values) { break }
        }
        guard let remaining else { return nil }
        return Self.saturatingSum(before.map { key, bytes in
            let left = remaining[key] ?? 0
            return bytes > left ? bytes - left : 0
        })
    }
}
