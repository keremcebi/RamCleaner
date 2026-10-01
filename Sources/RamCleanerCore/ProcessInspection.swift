import Foundation
import Darwin
import CMemory

public struct ProcessLaunchDetails: Codable, Sendable {
    public let sample: ProcessSample
    public let arguments: [String]
    public let workingDirectory: String?

    public var role: String {
        if arguments.contains("org.gradle.launcher.daemon.bootstrap.GradleDaemon") { return "Gradle build daemon" }
        if arguments.contains("org.jetbrains.kotlin.daemon.KotlinCompileDaemon") { return "Kotlin compiler daemon" }
        return sample.name
    }
    public var heapLimit: String? { arguments.last { $0.hasPrefix("-Xmx") }.map { String($0.dropFirst(4)) } }
    public var command: String {
        arguments.map { argument in
            if argument.isEmpty { return "''" }
            if argument.rangeOfCharacter(from: .whitespacesAndNewlines) != nil || argument.contains("'") {
                return "'" + argument.replacingOccurrences(of: "'", with: "'\\''") + "'"
            }
            return argument
        }.joined(separator: " ")
    }
}

public struct GradleBuildEvidence: Codable, Sendable, Equatable {
    public let projectDirectory: String
    public let date: Date
    public let line: String
}

public struct GradleInspection: Codable, Sendable {
    public let logPath: String
    public let firstBuild: GradleBuildEvidence?
    public let latestBuild: GradleBuildEvidence?
    public let latestFinish: Date?
    public let finishLine: String?
    public let configuration: GradleConfigurationEvidence?
    /// Explicit registry state, rather than an inference from quiet CPU or build output.
    public let daemonIdleSince: Date?

    private static func timestamp(_ line: String) -> Date? {
        let token = String(line.prefix { !$0.isWhitespace })
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd'T'HH:mm:ss.SSSZ"
        return formatter.date(from: token)
    }

    /// A daemon can remain idle while periodic registry messages push its state
    /// event out of the ordinary attribution tail. Search backward without skipping gaps.
    static func newestDaemonState(in text: String, processStart: Date) -> (date: Date, idle: Bool)? {
        var state: (date: Date, idle: Bool)?
        for raw in text.split(separator: "\n") {
            let line = String(raw)
            let idle = line.contains("[org.gradle.launcher.daemon.server.DaemonRegistryUpdater] Marking the daemon as idle,")
            let busy = line.contains("[org.gradle.launcher.daemon.server.DaemonRegistryUpdater] Marking the daemon as busy,") ||
                line.contains("[org.gradle.launcher.daemon.server.DefaultIncomingConnectionHandler] Received command: Build{")
            guard idle || busy, let date = timestamp(line), date >= processStart.addingTimeInterval(-2) else { continue }
            if state == nil || date > state!.date || (date == state!.date && busy) { state = (date, idle && !busy) }
        }
        return state
    }

    /// Chunks arrive from newest to oldest. Partial lines are carried into the next
    /// older chunk so an event at a chunk boundary cannot be silently skipped.
    static func stateInBackwardChunks(_ chunks: AnySequence<String>, processStart: Date) -> (date: Date, idle: Bool)? {
        var partial = ""
        for chunk in chunks {
            let combined = chunk + partial
            guard let newline = combined.firstIndex(of: "\n") else { partial = combined; continue }
            partial = String(combined[..<newline])
            let complete = String(combined[combined.index(after: newline)...])
            if let state = newestDaemonState(in: complete, processStart: processStart) { return state }
        }
        return newestDaemonState(in: partial, processStart: processStart)
    }

    /// Only timestamped daemon events are evidence; ordinary task output is ignored.
    public static func parse(head: String, tail: String, logPath: String, processStart: Date,
                             stateWindowComplete: Bool = true) -> GradleInspection? {
        guard let firstLine = head.split(separator: "\n").first,
              let logStart = timestamp(String(firstLine)),
              logStart >= processStart.addingTimeInterval(-2),
              logStart <= processStart.addingTimeInterval(60) else { return nil }
        var builds: [GradleBuildEvidence] = []
        var finish: (Date, String)?
        var state: (date: Date, idle: Bool)?
        // When a middle window is omitted, state must come from the tail. A build
        // may have started in the gap after an idle event in the header.
        let chunks = [(text: head, readState: stateWindowComplete), (text: tail, readState: true)]
        for chunk in chunks {
            for raw in chunk.text.split(separator: "\n") {
                let line = String(raw)
                let isBuild = line.contains("[org.gradle.launcher.daemon.server.DefaultIncomingConnectionHandler] Received command: Build{")
                let isFinish = line.contains("[org.gradle.launcher.daemon.server.exec.ExecuteBuild] The daemon has finished executing the build.")
                let isIdle = line.contains("[org.gradle.launcher.daemon.server.DaemonRegistryUpdater] Marking the daemon as idle,")
                let isBusy = line.contains("[org.gradle.launcher.daemon.server.DaemonRegistryUpdater] Marking the daemon as busy,")
                guard isBuild || isFinish || isIdle || isBusy else { continue }
                guard let date = timestamp(line), date >= processStart.addingTimeInterval(-2) else { continue }
                // Busy wins ties: a new request must invalidate previously recorded idle state.
                if chunk.readState && (isBuild || isBusy || isIdle) {
                    let idle = isIdle
                    if state == nil || date > state!.date || (date == state!.date && !idle) {
                        state = (date, idle)
                    }
                }
                if isBuild,
                   let start = line.range(of: ", currentDir="), let end = line.range(of: "}", range: start.upperBound..<line.endIndex) {
                    let path = String(line[start.upperBound..<end.lowerBound])
                    if path.hasPrefix("/") { builds.append(.init(projectDirectory: path, date: date, line: line)) }
                }
                if isFinish,
                   finish == nil || date > finish!.0 { finish = (date, line) }
            }
        }
        let ordered = builds.sorted { $0.date < $1.date }
        let latest = ordered.last
        // An older finish must never label a newer build as finished.
        if let latest, let recorded = finish, recorded.0 < latest.date { finish = nil }
        return GradleInspection(logPath: logPath, firstBuild: ordered.first, latestBuild: latest,
                                latestFinish: finish?.0, finishLine: finish?.1, configuration: nil,
                                daemonIdleSince: state?.idle == true ? state?.date : nil)
    }

    static func read(for details: ProcessLaunchDetails) -> GradleInspection? {
        guard let index = details.arguments.firstIndex(of: "org.gradle.launcher.daemon.bootstrap.GradleDaemon"),
              details.arguments.indices.contains(index + 1) else { return nil }
        let version = details.arguments[index + 1]
        guard !version.isEmpty, version.count <= 80,
              version.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-".contains($0)) }) else { return nil }
        let directory: URL
        if let cwd = details.workingDirectory, URL(fileURLWithPath: cwd).lastPathComponent == version {
            directory = URL(fileURLWithPath: cwd)
        } else {
            directory = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gradle/daemon/\(version)")
        }
        let url = directory.appendingPathComponent("daemon-\(details.sample.pid).out.log")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(),
              metadata.st_mode & S_IFMT == S_IFREG, metadata.st_size > 0 else { return nil }
        // Read bounded windows instead of loading potentially huge daemon logs.
        func window(offset: off_t, count: Int) -> String {
            var bytes = [UInt8](repeating: 0, count: count)
            let actual = bytes.withUnsafeMutableBytes { pread(fd, $0.baseAddress, count, offset) }
            guard actual > 0 else { return "" }
            return String(decoding: bytes.prefix(actual), as: UTF8.self)
        }
        let headSize = Int(min(metadata.st_size, 131_072))
        let head = window(offset: 0, count: headSize)
        let tailOffset = max(off_t(headSize), metadata.st_size - 524_288)
        var tail = tailOffset < metadata.st_size ? window(offset: tailOffset, count: Int(metadata.st_size - tailOffset)) : ""
        if tailOffset > headSize, let newline = tail.firstIndex(of: "\n") { tail = String(tail[tail.index(after: newline)...]) }
        guard let parsed = parse(head: head, tail: tail, logPath: url.path,
                                processStart: Date(timeIntervalSince1970: Double(details.sample.startSeconds)),
                                stateWindowComplete: tailOffset <= headSize) else { return nil }
        var idleSince = parsed.daemonIdleSince
        if idleSince == nil, tailOffset > headSize {
            let processStart = Date(timeIntervalSince1970: Double(details.sample.startSeconds))
            var offset = metadata.st_size
            var remaining = min(metadata.st_size, off_t(4 * 1_048_576))
            let chunks = AnySequence<String> {
                AnyIterator<String> {
                    guard remaining > 0 else { return nil }
                    let size = Int(min(remaining, 65_536))
                    offset -= off_t(size); remaining -= off_t(size)
                    return window(offset: offset, count: size)
                }
            }
            let state = stateInBackwardChunks(chunks, processStart: processStart)
            idleSince = state?.idle == true ? state?.date : nil
        }
        return GradleInspection(logPath: parsed.logPath, firstBuild: parsed.firstBuild, latestBuild: parsed.latestBuild,
                                latestFinish: parsed.latestFinish, finishLine: parsed.finishLine,
                                configuration: parsed.latestBuild.flatMap { GradleConfigurationEvidence.read(project: $0.projectDirectory) },
                                daemonIdleSince: idleSince)
    }
}

public struct GradleConfigurationEvidence: Codable, Sendable {
    public let path: String
    public let line: String

    static func read(project: String) -> GradleConfigurationEvidence? {
        let url = URL(fileURLWithPath: project).appendingPathComponent("gradle.properties")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var metadata = stat()
        guard fstat(fd, &metadata) == 0, metadata.st_uid == getuid(), metadata.st_mode & S_IFMT == S_IFREG,
              metadata.st_size > 0, metadata.st_size <= 65_536 else { return nil }
        var data = Data(count: Int(metadata.st_size))
        let count = data.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress, $0.count) }
        guard count == data.count else { return nil }
        let lines = String(decoding: data, as: UTF8.self).split(separator: "\n")
        guard let line = lines.last(where: {
            $0.trimmingCharacters(in: .whitespaces).hasPrefix("org.gradle.jvmargs=")
        }) else { return nil }
        return .init(path: url.path, line: String(line))
    }
}

public struct ProcessInspection: Codable, Sendable {
    public let inspectedAt: Date
    public let process: ProcessLaunchDetails
    public let ancestors: [ProcessLaunchDetails]
    public let gradle: GradleInspection?
    public let notes: [String]

    public static func read(_ expected: ProcessSample) throws -> ProcessInspection {
        guard let samples = ProcessSample.readAll() else { throw InspectionError.processChanged }
        return try ProcessInspectionSession(samples: samples).read(expected)
    }

    fileprivate static func read(_ expected: ProcessSample, session: ProcessInspectionSession) throws -> ProcessInspection {
        guard let current = session.byPID[expected.pid],
              current.startSeconds == expected.startSeconds, current.startMicroseconds == expected.startMicroseconds,
              current.path == expected.path else { throw InspectionError.processChanged }
        let process = try session.details(current)
        let byPID = session.byPID
        var ancestors: [ProcessLaunchDetails] = []
        var visited: Set<Int32> = [current.pid]
        var parent = current.parentPID
        var childStart = current.startSeconds
        while parent > 1, ancestors.count < 16, visited.insert(parent).inserted,
              let sample = byPID[parent], sample.startSeconds <= childStart,
              let inspected = try? session.details(sample) {
            ancestors.append(inspected)
            parent = sample.parentPID
            childStart = sample.startSeconds
        }
        let gradleProcess = ([process] + ancestors).first { $0.role == "Gradle build daemon" }
        let gradle = gradleProcess.flatMap { session.gradle(for: $0) }
        guard current.terminationStatus() == 0 else { throw InspectionError.processChanged }
        var notes: [String] = []
        if process.arguments.isEmpty { notes.append("Launch arguments are unavailable for this process.") }
        if parent == 1 {
            notes.append("\(ancestors.isEmpty ? "This process is" : "The oldest readable ancestor is") now parented by launchd (PID 1). The original launcher cannot be recovered from the live parent chain.")
        } else if parent > 1 {
            notes.append("Part of the parent chain is unavailable; launcher attribution is incomplete.")
        }
        if gradleProcess != nil && gradle == nil { notes.append("The Gradle daemon log is missing, unreadable, or does not match this process start time.") }
        if gradle?.latestBuild != nil && gradle?.latestFinish == nil {
            notes.append("No finish event was found after the latest build in the inspected log windows. This alone does not establish that a build is still running.")
        }
        if process.role == "Kotlin compiler daemon", gradleProcess != nil {
            notes.append("The live parent chain identifies Gradle as this Kotlin compiler's launcher. The log describes that Gradle daemon's builds; it does not identify which task launched the compiler.")
        }
        return ProcessInspection(inspectedAt: Date(), process: process, ancestors: ancestors, gradle: gradle, notes: notes)
    }

    fileprivate static func details(_ sample: ProcessSample) throws -> ProcessLaunchDetails {
        var arguments: UnsafeMutablePointer<CChar>?
        var size = 0
        var cwd = [CChar](repeating: 0, count: 4096)
        let result = sample.path.withCString { path in
            cwd.withUnsafeMutableBufferPointer {
                rc_inspect_process(sample.pid, sample.startSeconds, sample.startMicroseconds, path,
                                   &arguments, &size, $0.baseAddress, $0.count)
            }
        }
        defer { free(arguments) }
        guard result == 0 else { throw InspectionError.processChanged }
        let args: [String]
        if let arguments {
            let data = Data(bytes: arguments, count: size)
            // Keep empty arguments; drop only the final terminating NUL.
            args = data.dropLast().split(separator: 0, omittingEmptySubsequences: false).map { String(decoding: $0, as: UTF8.self) }
        } else { args = [] }
        let directory = cwd.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        return ProcessLaunchDetails(sample: sample, arguments: args, workingDirectory: directory.isEmpty ? nil : directory)
    }

    public enum InspectionError: LocalizedError {
        case processChanged
        public var errorDescription: String? { "This process exited, restarted, or is no longer readable. Refresh the list and inspect it again." }
    }

    public var displayText: String {
        func date(_ value: Date) -> String { DateFormatter.localizedString(from: value, dateStyle: .medium, timeStyle: .medium) }
        let sample = process.sample
        var lines = ["\(process.role) · PID \(sample.pid)", "Inspected: \(date(inspectedAt))",
                     "", "Physical footprint: \(sample.footprintBytes.map(MemoryFormatting.bytes) ?? "Unavailable")",
                     "Resident memory: \(MemoryFormatting.bytes(sample.residentBytes))",
                     "Started: \(date(Date(timeIntervalSince1970: Double(sample.startSeconds))))"]
        if let heap = process.heapLimit { lines.append("Java maximum heap: \(heap) (a limit, not current usage)") }
        if let development = DevelopmentProcessBridge.activity(from: self) {
            lines += ["", development.label, development.explanation]
            if let idle = development.idleSince { lines.append("Idle state recorded: \(date(idle))") }
        }
        if let gradle {
            lines += ["", "Gradle build evidence", "Log: \(gradle.logPath)"]
            if let first = gradle.firstBuild {
                lines += ["First build in inspected windows: \(first.projectDirectory)", "Received: \(date(first.date))"]
            }
            if let latest = gradle.latestBuild {
                lines += ["Latest recorded build: \(latest.projectDirectory)", "Received: \(date(latest.date))"]
            }
            if let finish = gradle.latestFinish { lines.append("Latest recorded finish: \(date(finish))") }
            if let configuration = gradle.configuration {
                lines += ["", "Current project configuration: \(configuration.path)", configuration.line,
                          "This is the file's current value; it may have changed since launch or been overridden."]
            }
        }
        if !notes.isEmpty { lines += [""] + notes }
        lines += ["", "Executable: \(sample.path)", "Working directory: \(process.workingDirectory ?? "Unavailable")",
                  "", "Live parent chain"]
        lines += ancestors.map { "\($0.role) · PID \($0.sample.pid)\n\($0.sample.path)" }
        if ancestors.isEmpty { lines.append("No readable live parent above PID \(sample.parentPID).") }
        lines += ["", "Launch command", process.command.isEmpty ? "Unavailable" : process.command]
        for ancestor in ancestors where !ancestor.command.isEmpty {
            lines += ["", "Parent command · PID \(ancestor.sample.pid)", ancestor.command]
        }
        if let gradle {
            lines += ["", "Recorded log lines"]
            if let first = gradle.firstBuild { lines.append(first.line) }
            if let latest = gradle.latestBuild, latest != gradle.firstBuild { lines.append(latest.line) }
            if let finish = gradle.finishLine { lines.append(finish) }
        }
        lines += ["", "Source: macOS process metadata and memory counters; Gradle log when available. Attribution reads the first 128 KiB and last 512 KiB. Daemon state searches backward up to 4 MiB in 64 KiB chunks. Working directory is current, not necessarily the directory at launch."]
        return lines.joined(separator: "\n")
    }
}

/// Reuses one native snapshot and each ancestor/log read across a batch.
final class ProcessInspectionSession {
    let byPID: [Int32: ProcessSample]
    private var launchDetails: [ProcessIdentity: ProcessLaunchDetails] = [:]
    private var gradleReports: [ProcessIdentity: GradleInspection] = [:]
    private var gradleRead: Set<ProcessIdentity> = []

    init(samples: [ProcessSample]) {
        byPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
    }
    func read(_ sample: ProcessSample) throws -> ProcessInspection {
        try ProcessInspection.read(sample, session: self)
    }
    fileprivate func details(_ sample: ProcessSample) throws -> ProcessLaunchDetails {
        let key = ProcessIdentity(sample)
        if let cached = launchDetails[key] { return cached }
        let result = try ProcessInspection.details(sample)
        launchDetails[key] = result
        return result
    }
    fileprivate func gradle(for details: ProcessLaunchDetails) -> GradleInspection? {
        let key = ProcessIdentity(details.sample)
        if gradleRead.contains(key) { return gradleReports[key] }
        gradleRead.insert(key)
        let result = GradleInspection.read(for: details)
        gradleReports[key] = result
        return result
    }
}
