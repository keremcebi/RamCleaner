import Foundation

/// Display ownership only. These groups never authorize cleanup or termination.
public enum MemoryWorkloadGrouping {
    public static func kinds(samples: [ProcessSample], apps: [AppIdentity]) -> [Int32: ProcessMemorySegment.Kind] {
        let byPID = Dictionary(samples.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var identities = apps
        var knownPaths = Set(apps.map(\.bundlePath))
        // Identify app bundles even when their main process has gone or is not a regular GUI app.
        // System app services are classified separately; generic Web App launchers need NSWorkspace identity.
        for sample in samples.sorted(by: { $0.pid < $1.pid }) {
            guard let bundle = bundlePath(sample.path), !knownPaths.contains(bundle),
                  !bundle.hasPrefix("/System/"), !isSimulator(sample),
                  !sample.path.contains("/Contents/Developer/"),
                  !bundle.hasSuffix("/Web App.app") else { continue }
            knownPaths.insert(bundle)
            identities.append(AppIdentity(pid: sample.pid, name: URL(fileURLWithPath: bundle).deletingPathExtension().lastPathComponent,
                                          bundlePath: bundle, bundleIdentifier: nil))
        }
        var owners: [Int32: AppIdentity] = [:]
        for usage in AppGrouping.group(apps: identities, processes: samples) {
            for pid in usage.processIDs { owners[pid] = usage.app }
        }
        // A coalition is usable only when every identified app root in it agrees on one app.
        var coalitionApps: [UInt64: [String: AppIdentity]] = [:]
        for app in identities {
            guard let coalition = byPID[app.pid]?.resourceCoalitionID, coalition != 0 else { continue }
            coalitionApps[coalition, default: [:]][appKey(app)] = app
        }
        let coalitions = coalitionApps.compactMapValues { $0.count == 1 ? $0.values.first : nil }
        // Background apps may be absent from NSWorkspace. Every process executing
        // inside an identified bundle is an ownership boundary, including multiple
        // instances and detached helpers whose external workers inherit that app.
        var appRoots = Dictionary(identities.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        let appPaths = identities.filter { !$0.bundlePath.isEmpty }.sorted { $0.bundlePath.count > $1.bundlePath.count }
        for sample in samples where appRoots[sample.pid] == nil {
            // Xcode's Python or sourcekit-lsp started by VS Code belongs to VS Code, not to Xcode.
            if isLaunchedDeveloperTool(sample, byPID: byPID) { continue }
            appRoots[sample.pid] = appPaths.first { sample.path.hasPrefix($0.bundlePath + "/") }
        }
        let rootPIDs = Set(appRoots.keys)
        var folderKinds: [String: ProcessMemorySegment.Kind] = [:]
        var result: [Int32: ProcessMemorySegment.Kind] = [:]
        for sample in samples {
            let ancestors = chain(sample, byPID: byPID, appRoots: rootPIDs)
            let launchedTool = isLaunchedDeveloperTool(sample, byPID: byPID)
            let owner = ancestors.last.flatMap { appRoots[$0.pid] } ?? (launchedTool ? nil : owners[sample.pid]) ??
                sample.resourceCoalitionID.flatMap { coalitions[$0] }
            let kind: ProcessMemorySegment.Kind
            if ancestors.contains(where: isSimulator) || owner?.name == "Simulator" {
                kind = .simulators
            } else if ancestors.contains(where: isAgent) || owner.map({
                ["Codex", "Claude"].contains($0.name) ||
                    ["com.openai.codex", "com.anthropic.claudefordesktop"].contains($0.bundleIdentifier ?? "")
            }) == true {
                kind = .aiAgents
            } else if let owner, isMusic(owner) {
                kind = .youTubeMusic
            } else if let owner, isVSCode(owner) {
                kind = .vscode
            } else if isDevelopment(sample), ancestors.compactMap({ owners[$0.pid] }).contains(where: isVSCode) {
                kind = .vscode
            } else if let owner, !isBackgroundApp(owner), !isTerminal(owner) {
                kind = .app(id: appKey(owner), name: friendlyName(owner.name))
            } else if isWebKit(sample) {
                // No readable owner or unique coalition: Safari is not assumed.
                kind = .sharedWebKit
            } else if isSystem(sample) {
                let path = sample.path.lowercased()
                kind = path.contains("widget") || path.contains("poster") || path.contains("wallpaper")
                    ? .widgets : .macOS
            } else if ancestors.contains(where: isDevelopment) {
                // A cwd basename is not enough. Require a project manifest in a readable current folder.
                let cwd = ancestors.first(where: isDevelopment)?.workingDirectory
                if let cwd {
                    if folderKinds[cwd] == nil {
                        folderKinds[cwd] = projectRoot(cwd).map { .developmentProject(path: $0) } ?? .developmentTools
                    }
                    kind = folderKinds[cwd] ?? .developmentTools
                } else {
                    kind = .developmentTools
                }
            } else if let owner {
                kind = .app(id: appKey(owner), name: friendlyName(owner.name))
            } else {
                kind = .process(ProcessMemoryIdentity(sample))
            }
            result[sample.pid] = kind
        }
        return result
    }

    private static func chain(_ sample: ProcessSample, byPID: [Int32: ProcessSample], appRoots: Set<Int32>) -> [ProcessSample] {
        var result: [ProcessSample] = []
        var cursor: ProcessSample? = sample
        var visited: Set<Int32> = []
        while let value = cursor, visited.insert(value.pid).inserted {
            result.append(value)
            // An independently identified app launched by an agent still owns its own workers.
            if appRoots.contains(value.pid) { break }
            cursor = value.parentPID > 1 ? byPID[value.parentPID] : nil
        }
        return result
    }

    private static func executable(_ sample: ProcessSample) -> String {
        sample.path.split(separator: "/").last.map { $0.lowercased() } ?? sample.name.lowercased()
    }

    private static func isAgent(_ sample: ProcessSample) -> Bool {
        ["codex", "claude", "codex-code-mode-host"].contains(executable(sample)) ||
            sample.path.lowercased().contains("/codex.app/contents/") ||
            sample.path.lowercased().contains("/claude.app/contents/")
    }

    /// A command-line tool inside an app's developer folder, started by a process outside that app.
    private static func isLaunchedDeveloperTool(_ sample: ProcessSample, byPID: [Int32: ProcessSample]) -> Bool {
        guard let bundle = bundlePath(sample.path), sample.path.hasPrefix(bundle + "/Contents/Developer/"),
              sample.parentPID > 1, let parent = byPID[sample.parentPID] else { return false }
        return !parent.path.hasPrefix(bundle + "/")
    }

    private static func isSimulator(_ sample: ProcessSample) -> Bool {
        let path = sample.path.lowercased()
        return path.contains(".simruntime/") || path.contains("/coresimulator/") ||
            path.contains("/simulator.app/contents/") ||
            ["launchd_sim", "simmetalhost", "simrenderserver"].contains(executable(sample))
    }

    private static func isDevelopment(_ sample: ProcessSample) -> Bool {
        let name = executable(sample)
        return ["node", "deno", "bun", "dart", "flutter", "uv", "java", "gradle", "sourcekit-lsp", "swift", "swiftc", "adb"].contains(name) ||
            name == "python" || name.hasPrefix("python3") || !sample.listeningPorts.isEmpty ||
            sample.path.lowercased().contains("/android/sdk/emulator/")
    }

    private static func isSystem(_ sample: ProcessSample) -> Bool {
        ["/System/", "/usr/libexec/", "/usr/sbin/", "/sbin/", "/Library/Apple/"].contains { sample.path.hasPrefix($0) }
    }

    private static func isWebKit(_ sample: ProcessSample) -> Bool {
        sample.path.contains("/WebKit.framework/") || sample.name.hasPrefix("com.apple.WebKit.")
    }

    private static func bundlePath(_ path: String) -> String? {
        guard let end = path.range(of: ".app/") else { return nil }
        return String(path[..<end.upperBound].dropLast())
    }

    private static func appKey(_ app: AppIdentity) -> String {
        // Include bundle location so separate installations do not share attribution.
        app.bundlePath.isEmpty ? (app.bundleIdentifier ?? "pid:\(app.pid)") : app.bundlePath
    }

    private static func isMusic(_ app: AppIdentity) -> Bool {
        [app.name, URL(fileURLWithPath: app.bundlePath).deletingPathExtension().lastPathComponent].contains {
            ["yt music", "youtube music", "youtube-music"].contains($0.lowercased())
        }
    }

    private static func isVSCode(_ app: AppIdentity) -> Bool {
        app.bundleIdentifier == "com.microsoft.VSCode" ||
            ["Visual Studio Code", "Visual Studio Code - Insiders"].contains(app.name) ||
            app.bundlePath.lowercased().contains("/visual studio code")
    }

    private static func isTerminal(_ app: AppIdentity) -> Bool {
        ["com.apple.Terminal", "com.googlecode.iterm2"].contains(app.bundleIdentifier ?? "") ||
            ["Terminal", "iTerm2"].contains(app.name)
    }

    private static func isBackgroundApp(_ app: AppIdentity) -> Bool {
        ["com.apple.finder", "com.apple.dock", "com.apple.Spotlight", "com.apple.controlcenter",
         "com.apple.notificationcenterui", "com.apple.loginwindow"].contains(app.bundleIdentifier ?? "") ||
            ["Finder", "Dock", "Spotlight", "Control Center", "Notification Center", "loginwindow"].contains(app.name)
    }

    private static func friendlyName(_ name: String) -> String {
        ["Google Chrome": "Chrome", "Google Chrome Canary": "Chrome Canary"][name] ?? name
    }

    private static func projectRoot(_ cwd: String) -> String? {
        guard cwd.hasPrefix("/"),
              !["/System/", "/usr/", "/opt/", "/bin/", "/sbin/", "/Library/"].contains(where: { cwd.hasPrefix($0) }) else { return nil }
        let parts = URL(fileURLWithPath: cwd).pathComponents
        guard !parts.contains(where: { $0.hasSuffix(".app") || ["Library", "node_modules", ".gradle", ".android"].contains($0) }) else { return nil }
        var folder = URL(fileURLWithPath: cwd).standardizedFileURL
        let home = FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
        let markers = [".git", "Package.swift", "package.json", "pubspec.yaml", "pyproject.toml", "Cargo.toml", "go.mod", "build.gradle", "build.gradle.kts"]
        // Bound filesystem work and avoid assigning generic home/runtime folders to a project.
        for _ in 0..<8 {
            guard folder.path != home, folder.pathComponents.count > 2 else { return nil }
            if markers.contains(where: { FileManager.default.fileExists(atPath: folder.appendingPathComponent($0).path) }) {
                return folder.path
            }
            folder.deleteLastPathComponent()
        }
        return nil
    }
}
