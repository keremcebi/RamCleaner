import Foundation

/// A short answer for a process row; detailed commands are never retained here.
public struct ProcessOriginSummary: Codable, Sendable, Equatable {
    public let message: String
    public let evidence: String

    public static let unavailable = ProcessOriginSummary(
        message: "Original launcher unknown.", evidence: "Launch metadata is unavailable or the process changed during inspection.")

    public static func make(from inspection: ProcessInspection) -> ProcessOriginSummary {
        let process = inspection.process
        let parents = inspection.ancestors
        let gradle = inspection.gradle
        let gradleSource = gradle.map { "Build requests recorded in \($0.logPath)." } ?? "Java launch arguments."
        if process.role == "Gradle build daemon" {
            if let first = gradle?.firstBuild {
                let project = projectName(first.projectDirectory)
                let android = URL(fileURLWithPath: first.projectDirectory).lastPathComponent == "android"
                let build = android ? "an Android build" : "a Gradle build"
                let startedNearLaunch = first.date.timeIntervalSince1970 - Double(process.sample.startSeconds) <= 120
                return .init(message: startedNearLaunch ? "Started by \(build) in \(project)." : "Used by \(build) in \(project).",
                             evidence: gradleSource + " Project: \(first.projectDirectory). The original IDE or terminal is not recorded.")
            }
            return .init(message: "Started for Gradle builds; project unknown.", evidence: gradleSource)
        }
        if process.role == "Kotlin compiler daemon" {
            if parents.contains(where: { $0.role == "Gradle build daemon" }) {
                if let first = gradle?.firstBuild, first.projectDirectory == gradle?.latestBuild?.projectDirectory {
                    return .init(message: "Started by Gradle to compile Kotlin in \(projectName(first.projectDirectory)).",
                                 evidence: "Live Gradle parent. " + gradleSource + " This identifies the project used by Gradle, not the exact compiler task.")
                }
                return .init(message: "Started by Gradle to compile Kotlin.", evidence: "Live Gradle parent and Kotlin compiler launch arguments.")
            }
            return .init(message: "Kotlin build compiler; original launcher unknown.", evidence: "Kotlin compiler launch arguments; no readable Gradle parent.")
        }

        let ownApp = appName(process.sample.path)
        let parentApp = parents.compactMap { appName($0.sample.path) }.first
        let isWebKit = process.sample.path.contains("/WebKit.framework/") || process.sample.name.hasPrefix("com.apple.WebKit.")
        if isWebKit, parentApp == nil {
            return .init(message: "Web content worker; requesting app unknown.",
                         evidence: "Shared WebKit executable; no readable application in its parent chain.")
        }
        if let launcher = parentApp {
            let purpose: String
            if process.arguments.contains("--type=renderer") {
                purpose = launcher.hasPrefix("Chrome") ? " to display web pages" : " to render its interface"
            } else if process.arguments.contains("--type=gpu-process") {
                purpose = " for graphics acceleration"
            } else if process.arguments.contains(where: { $0.contains("utility-sub-type=network.mojom.NetworkService") }) {
                purpose = " to handle network requests"
            } else if process.arguments.contains("mcp-server") || process.arguments.contains("--mcp") {
                purpose = " as an MCP server"
            } else if isWebKit {
                purpose = " to display web content"
            } else if process.arguments.contains("--type=utility") {
                purpose = " for background services"
            } else {
                purpose = ""
            }
            if launcher == "VS Code" {
                if let folder = vscodeWorkingFolder(process: process, parents: parents) {
                    return .init(message: "Started by \(launcher)\(purpose). Folder: \(projectName(folder.path)).",
                                 evidence: parentEvidence(parents) + " " + folder.evidence)
                }
                return .init(message: "Started by \(launcher)\(purpose).",
                             evidence: parentEvidence(parents) + " No specific project folder is identifiable from the live working directories. Shared editor helpers may serve multiple folders.")
            }
            return .init(message: "Started by \(launcher)\(purpose).", evidence: parentEvidence(parents))
        }
        if let parent = parents.first {
            let launcher = URL(fileURLWithPath: parent.sample.path).lastPathComponent
            return .init(message: "Started by \(launcher.isEmpty ? parent.sample.name : launcher).", evidence: parentEvidence(parents))
        }
        if let ownApp {
            return .init(message: "\(ownApp) process; original launcher unknown.", evidence: "Application executable. The original launcher is not available in the live parent chain.")
        }
        return .init(message: "Original launcher unknown.", evidence: "No readable live parent identifies what launched this process.")
    }

    /// Working directories describe live context, not a historical launch directory.
    /// Stop at the application boundary: a shared editor's cwd does not identify a child's project.
    private static func vscodeWorkingFolder(process: ProcessLaunchDetails, parents: [ProcessLaunchDetails])
        -> (path: String, evidence: String)? {
        for details in [process] + parents {
            if appName(details.sample.path) != nil { break }
            guard let cwd = details.workingDirectory, let path = meaningfulWorkingFolder(cwd) else { continue }
            let source = details.sample.pid == process.sample.pid ? "Process" : "Ancestor \(details.sample.name)"
            return (path, "\(source) (PID \(details.sample.pid)) current working folder: \(path). This is current context, not a verified VS Code workspace or the folder at launch.")
        }
        return nil
    }

    private static func meaningfulWorkingFolder(_ cwd: String) -> String? {
        guard cwd.hasPrefix("/") else { return nil }
        let path = (cwd as NSString).standardizingPath
        let generic = ["/", "/Users", "/Volumes", "/Applications", "/System", "/Library",
                       "/usr", "/usr/local", "/opt", "/opt/homebrew", "/bin", "/sbin", "/dev",
                       "/private", "/tmp", "/private/tmp", "/var", "/private/var",
                       FileManager.default.homeDirectoryForCurrentUser.path]
        guard !generic.contains(path) else { return nil }
        let components = URL(fileURLWithPath: path).pathComponents
        // Home roots, application resources, and common runtime/cache directories are not project evidence.
        guard !(components.count == 3 && components[1] == "Users"),
              !components.contains(where: { $0.hasSuffix(".app") || ["Library", ".gradle", ".android", "node_modules"].contains($0) }),
              !["/System/", "/usr/", "/bin/", "/sbin/", "/dev/"].contains(where: { path.hasPrefix($0) }) else { return nil }
        return path
    }

    private static func projectName(_ path: String) -> String {
        var url = URL(fileURLWithPath: path)
        if ["android", "ios"].contains(url.lastPathComponent) { url.deleteLastPathComponent() }
        return compact(url.lastPathComponent)
    }
    private static func appName(_ path: String) -> String? {
        guard let end = path.range(of: ".app/Contents/") else { return nil }
        let name = URL(fileURLWithPath: String(path[..<end.lowerBound])).lastPathComponent
        let friendly = ["Visual Studio Code": "VS Code", "Google Chrome": "Chrome", "Google Chrome Canary": "Chrome Canary"]
        return compact(friendly[name] ?? name)
    }
    private static func compact(_ value: String) -> String {
        let text = value.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
        return text.count > 48 ? String(text.prefix(45)) + "…" : text
    }
    private static func parentEvidence(_ parents: [ProcessLaunchDetails]) -> String {
        "Live parent chain: " + parents.map { "\($0.sample.name) (PID \($0.sample.pid))" }.joined(separator: " → ") + "."
    }
}

/// Inspects every high-memory process, including off-page rows. Stores only short answers.
public actor ProcessOriginInspector {
    private struct Cached {
        let date: TimeInterval
        let summary: ProcessOriginSummary
    }
    private var cache: [ProcessIdentity: Cached] = [:]
    private let refreshInterval: TimeInterval

    public init(refreshInterval: TimeInterval = 60) { self.refreshInterval = refreshInterval }

    public nonisolated static func inspect(entries: [ProcessEntry], samples: [ProcessSample]) -> [ProcessIdentity: ProcessOriginSummary] {
        let session = ProcessInspectionSession(samples: samples)
        return Dictionary(entries.map { entry in
            let summary = (try? session.read(entry.sample)).map { ProcessOriginSummary.make(from: $0) } ?? .unavailable
            return (ProcessIdentity(entry.sample), summary)
        }, uniquingKeysWith: { first, _ in first })
    }

    public func summaries(entries: [ProcessEntry], samples: [ProcessSample],
                          now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> [ProcessIdentity: ProcessOriginSummary] {
        let identities = Set(entries.map { ProcessIdentity($0.sample) })
        cache = cache.filter { identities.contains($0.key) }
        let session = ProcessInspectionSession(samples: samples)
        for entry in entries {
            let key = ProcessIdentity(entry.sample)
            if let cached = cache[key], now >= cached.date, now - cached.date < refreshInterval { continue }
            let summary: ProcessOriginSummary
            do { summary = .make(from: try session.read(entry.sample)) }
            catch { summary = .unavailable }
            cache[key] = Cached(date: now, summary: summary)
        }
        return cache.mapValues(\.summary)
    }
}
