import XCTest
@testable import RamCleanerCore

final class MemoryWorkloadGroupingTests: XCTestCase {
    private let mb: UInt64 = 1_048_576
    private func sample(_ pid: Int32, parent: Int32 = 1, path: String, bytes: UInt64 = 40 * 1_048_576,
                        footprint: UInt64? = nil, coalition: UInt64? = nil) -> ProcessSample {
        ProcessSample(pid: pid, parentPID: parent, residentBytes: bytes, name: URL(fileURLWithPath: path).lastPathComponent,
                      path: path, startSeconds: 100, footprintBytes: footprint, resourceCoalitionID: coalition)
    }

    func testAppFamiliesAggregateBeforeThresholdAndAgentWorkersAreExclusive() {
        let code = "/Applications/Visual Studio Code.app"
        let samples = [sample(10, path: code + "/Contents/MacOS/Electron", footprint: 30 * mb),
                       sample(11, parent: 10, path: code + "/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper"),
                       sample(12, parent: 10, path: code + "/Contents/Frameworks/Code Helper.app/Contents/MacOS/Code Helper"),
                       sample(13, parent: 10, path: "/tools/codex"),
                       sample(14, parent: 13, path: "/tools/node"),
                       sample(15, parent: 10, path: "/Applications/Xcode.app/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/sourcekit-lsp")]
        var history = ProcessMemoryHistory()
        history.record(samples: samples, apps: [AppIdentity(pid: 10, name: "Visual Studio Code", bundlePath: code,
                                                         bundleIdentifier: "com.microsoft.VSCode")], now: 1)
        let segments = history.bars(now: 1)[0].segments
        XCTAssertEqual(segments.map(\.kind), [.aiAgents, .vscode])
        XCTAssertEqual(segments.map(\.bytes), [80 * mb, 150 * mb])
        XCTAssertEqual(segments.map(\.processCount), [2, 4])
        XCTAssertEqual(Set(segments.flatMap(\.members).map(\.identity)).count, samples.count)
        XCTAssertEqual(segments.reduce(0) { $0 + $1.bytes }, 230 * mb)
    }

    func testSimulatorRuntimeWidgetsAndServicesStaySeparateFromHostServices() {
        let runtime = "/Library/Developer/CoreSimulator/Volumes/iOS/Library/Developer/CoreSimulator/Profiles/Runtimes/iOS.simruntime/Contents/Resources/RuntimeRoot"
        let samples = [sample(10, path: runtime + "/System/Library/CoreServices/SpringBoard.app/SpringBoard"),
                       sample(11, path: runtime + "/System/Library/WidgetKit/WeatherWidget"),
                       sample(12, path: "/tools/launchd_sim"),
                       sample(13, parent: 12, path: "/usr/libexec/sharingd"),
                       sample(14, path: "/tools/SimMetalHost"),
                       sample(15, path: "/System/Library/WidgetKit/WeatherWidget"),
                       sample(16, path: "/System/Library/CoreServices/Dock.app/Contents/MacOS/Dock"),
                       sample(17, path: "/tools/WeatherWidget")]
        let kinds = MemoryWorkloadGrouping.kinds(samples: samples, apps: [])
        for pid: Int32 in 10...14 { XCTAssertEqual(kinds[pid], .simulators) }
        XCTAssertEqual(kinds[15], .widgets)
        XCTAssertEqual(kinds[16], .macOS)
        XCTAssertEqual(kinds[17], .process(ProcessMemoryIdentity(samples[7])))
    }

    func testUniqueCoalitionsAttributeDetachedWebKitButAmbiguousCoalitionsDoNot() {
        let safari = AppIdentity(pid: 10, name: "Safari", bundlePath: "/Applications/Safari.app", bundleIdentifier: "com.apple.Safari")
        let other = AppIdentity(pid: 20, name: "Notes", bundlePath: "/System/Applications/Notes.app", bundleIdentifier: "com.apple.Notes")
        let webkit = "/System/Library/Frameworks/WebKit.framework/XPCServices/com.apple.WebKit.WebContent.xpc/Contents/MacOS/com.apple.WebKit.WebContent"
        let samples = [sample(10, path: safari.bundlePath + "/Contents/MacOS/Safari", coalition: 77),
                       sample(11, path: webkit, coalition: 77), sample(12, path: webkit),
                       sample(20, path: other.bundlePath + "/Contents/MacOS/Notes", coalition: 88),
                       sample(21, path: webkit, coalition: 88)]
        let kinds = MemoryWorkloadGrouping.kinds(samples: samples, apps: [safari, other])
        XCTAssertEqual(kinds[11], .app(id: safari.bundlePath, name: "Safari"))
        XCTAssertEqual(kinds[12], .sharedWebKit)
        XCTAssertEqual(kinds[21], .app(id: other.bundlePath, name: "Notes"))
        let ambiguous = [samples[0], samples[1], sample(20, path: other.bundlePath + "/Contents/MacOS/Notes", coalition: 77)]
        XCTAssertEqual(MemoryWorkloadGrouping.kinds(samples: ambiguous, apps: [safari, other])[11], .sharedWebKit)
    }

    func testDetachedAppHelpersUseBundleWhileTerminalRuntimesUseDevelopmentTools() {
        let chrome = "/Applications/Google Chrome.app"
        let terminal = AppIdentity(pid: 20, name: "Terminal", bundlePath: "/System/Applications/Utilities/Terminal.app", bundleIdentifier: "com.apple.Terminal")
        let samples = [sample(10, path: chrome + "/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"),
                       sample(11, path: chrome + "/Contents/Frameworks/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"),
                       sample(20, path: terminal.bundlePath + "/Contents/MacOS/Terminal"),
                       sample(21, parent: 20, path: "/opt/homebrew/bin/node"),
                       sample(22, parent: 21, path: "/tools/worker"),
                       sample(23, path: "/opt/homebrew/bin/python3.11")]
        let kinds = MemoryWorkloadGrouping.kinds(samples: samples, apps: [terminal])
        XCTAssertEqual(kinds[10], .app(id: chrome, name: "Chrome"))
        XCTAssertEqual(kinds[11], kinds[10])
        for pid: Int32 in 21...23 { XCTAssertEqual(kinds[pid], .developmentTools) }
    }

    func testXcodeDeveloperToolsStartedByAnotherAppBelongToThatApp() {
        let xcode = "/Applications/Xcode.app"
        let vscode = AppIdentity(pid: 30, name: "Code", bundlePath: "/Applications/Visual Studio Code.app", bundleIdentifier: "com.microsoft.VSCode")
        let samples = [sample(10, path: xcode + "/Contents/Developer/Library/Xcode/Agents/Xcode Service.app/Contents/MacOS/Xcode Service"),
                       sample(11, parent: 10, path: xcode + "/Contents/SharedFrameworks/SwiftBuild.framework/Versions/A/PlugIns/SWBBuildService.bundle/Contents/MacOS/SWBBuildService"),
                       sample(12, path: xcode + "/Contents/SharedFrameworks/SourceKit.framework/Versions/A/XPCServices/com.apple.dt.SKAgent.xpc/Contents/MacOS/com.apple.dt.SKAgent"),
                       sample(30, path: vscode.bundlePath + "/Contents/MacOS/Code"),
                       sample(31, parent: 30, path: vscode.bundlePath + "/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)"),
                       sample(32, parent: 31, path: xcode + "/Contents/Developer/Library/Frameworks/Python3.framework/Versions/3.9/Resources/Python.app/Contents/MacOS/Python"),
                       sample(33, parent: 31, path: xcode + "/Contents/Developer/Toolchains/XcodeDefault.xctoolchain/usr/bin/sourcekit-lsp")]
        let kinds = MemoryWorkloadGrouping.kinds(samples: samples, apps: [vscode])
        XCTAssertEqual(kinds[10], .app(id: xcode, name: "Xcode"))
        XCTAssertEqual(kinds[11], kinds[10])
        XCTAssertEqual(kinds[12], kinds[10])
        XCTAssertEqual(kinds[32], .vscode)
        XCTAssertEqual(kinds[33], .vscode)
    }

    func testDisplayLimitKeepsMemoryAndEveryMemberAndDoesNotShuffleOnCrossingThreshold() {
        var history = ProcessMemoryHistory()
        let samples = (10...21).map { sample(Int32($0), path: "/tools/worker\($0)", bytes: UInt64($0) * 20 * mb) }
        history.record(samples: samples + [samples[0]], now: 1)
        let first = history.bars(now: 1)[0]
        XCTAssertEqual(first.segments.count, 8)
        XCTAssertEqual(first.totalBytes, history.frames[0].totalBytes)
        XCTAssertEqual(first.segments.flatMap(\.members).count, samples.count)
        XCTAssertEqual(Set(first.segments.flatMap(\.members).map(\.identity)).count, samples.count)
        let second = samples.map { sample($0.pid, path: $0.path, bytes: mb) }
        history.record(samples: second, now: 2)
        XCTAssertEqual(history.bars(now: 2).last?.segments.map(\.kind), first.segments.map(\.kind))
        XCTAssertEqual(history.bars(now: 2).last?.totalBytes, Double(12 * mb))
        // Core workloads that start later get a visible entry even if slots were full.
        history.record(samples: second + [sample(30, path: "/tools/codex", bytes: mb)], now: 3)
        let last = history.bars(now: 3).last!
        XCTAssertEqual(last.segments.count, 8)
        XCTAssertTrue(last.segments.contains { $0.kind == .aiAgents })
        XCTAssertEqual(last.segments.flatMap(\.members).count, 13)
        XCTAssertEqual(last.totalBytes, Double(13 * mb))
    }

    func testAppGroupIdentitySurvivesRestartWhileProcessIdentityDoesNot() {
        let bundle = "/Applications/Blender.app"
        var history = ProcessMemoryHistory()
        history.record(samples: [sample(10, path: bundle + "/Contents/MacOS/Blender", bytes: 200 * mb)], now: 1)
        history.record(samples: [sample(20, path: bundle + "/Contents/MacOS/Blender", bytes: 100 * mb)], now: 2)
        let bars = history.bars(now: 2)
        XCTAssertEqual(bars[0].segments[0].kind, bars[1].segments[0].kind)
        XCTAssertNotEqual(bars[0].segments[0].members[0].identity, bars[1].segments[0].members[0].identity)
    }

    func testIndependentAppStartedByAgentKeepsItsOwnWorkers() {
        let safari = AppIdentity(pid: 20, name: "Safari", bundlePath: "/Applications/Safari.app", bundleIdentifier: "com.apple.Safari")
        let samples = [sample(10, path: "/tools/codex"),
                       sample(20, parent: 10, path: safari.bundlePath + "/Contents/MacOS/Safari"),
                       sample(21, parent: 20, path: "/System/Library/Frameworks/WebKit.framework/helper")]
        let kinds = MemoryWorkloadGrouping.kinds(samples: samples, apps: [safari])
        XCTAssertEqual(kinds[10], .aiAgents)
        XCTAssertEqual(kinds[20], .app(id: safari.bundlePath, name: "Safari"))
        XCTAssertEqual(kinds[21], kinds[20])
    }

    func testBackgroundBlenderLaunchedByAgentsOwnsEveryInstanceAndWorker() throws {
        let codex = AppIdentity(pid: 10, name: "Codex", bundlePath: "/Applications/Codex.app",
                                bundleIdentifier: "com.openai.codex")
        let blender = "/Applications/Blender.app"
        let samples = [sample(10, path: codex.bundlePath + "/Contents/MacOS/Codex", coalition: 77),
                       sample(11, parent: 10, path: "/tools/claude", coalition: 77),
                       sample(12, parent: 11, path: "/bin/zsh", coalition: 77),
                       sample(13, parent: 11, path: "/tools/node", coalition: 77),
                       sample(20, parent: 12, path: blender + "/Contents/MacOS/Blender", bytes: 200 * mb, coalition: 77),
                       sample(21, parent: 20, path: "/tools/python3", coalition: 77),
                       sample(22, parent: 10, path: blender + "/Contents/MacOS/Blender", bytes: 300 * mb, coalition: 77),
                       sample(23, parent: 22, path: "/tools/bake-worker", coalition: 77),
                       sample(24, path: blender + "/Contents/Helpers/render-worker"),
                       sample(25, parent: 24, path: "/tools/render-worker")]
        // Background Blender is absent from NSWorkspace's app identities.
        let kinds = MemoryWorkloadGrouping.kinds(samples: samples, apps: [codex])
        for pid: Int32 in 10...13 { XCTAssertEqual(kinds[pid], .aiAgents) }
        for pid: Int32 in 20...25 { XCTAssertEqual(kinds[pid], .app(id: blender, name: "Blender")) }
        XCTAssertEqual(MemoryWorkloadGrouping.kinds(samples: samples.reversed(), apps: [codex]), kinds)

        var history = ProcessMemoryHistory()
        history.record(samples: samples, apps: [codex], now: 1)
        let bar = try XCTUnwrap(history.bars(now: 1).first)
        let segment = try XCTUnwrap(bar.segments.first { $0.kind == .app(id: blender, name: "Blender") })
        XCTAssertEqual(segment.bytes, 660 * mb)
        XCTAssertEqual(Set(segment.members.map { $0.identity.pid }), Set(Int32(20)...Int32(25)))
        XCTAssertEqual(bar.segments.first { $0.kind == .aiAgents }?.bytes, 160 * mb)
        XCTAssertEqual(bar.totalBytes, Double(samples.reduce(0) { $0 + $1.residentBytes }))
        XCTAssertEqual(Set(bar.segments.flatMap(\.members).map(\.identity)).count, samples.count)
    }

    func testDevelopmentFoldersRequireProjectEvidenceAndDoNotUseSharedEditorContext() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let child = folder.appendingPathComponent("src")
        try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        try Data("{}".utf8).write(to: folder.appendingPathComponent("package.json"))
        func runtime(_ pid: Int32, cwd: String?, parent: Int32 = 1, name: String = "node") -> ProcessSample {
            ProcessSample(pid: pid, parentPID: parent, residentBytes: mb, name: name, path: "/tools/" + name,
                          startSeconds: 100, project: "misleading-basename", workingDirectory: cwd)
        }
        let code = AppIdentity(pid: 20, name: "Visual Studio Code", bundlePath: "/Applications/Visual Studio Code.app", bundleIdentifier: "com.microsoft.VSCode")
        let samples = [runtime(10, cwd: child.path), runtime(11, cwd: nil, parent: 10, name: "worker"),
                       runtime(12, cwd: nil), runtime(13, cwd: FileManager.default.homeDirectoryForCurrentUser.path),
                       runtime(14, cwd: "/Users/test/Library/node_modules/tool"),
                       runtime(20, cwd: child.path, name: "Electron"), runtime(21, cwd: nil, parent: 20)]
        let kinds = MemoryWorkloadGrouping.kinds(samples: samples, apps: [code])
        XCTAssertEqual(kinds[10], .developmentProject(path: folder.standardizedFileURL.path))
        XCTAssertEqual(kinds[11], kinds[10])
        for pid: Int32 in 12...14 { XCTAssertEqual(kinds[pid], .developmentTools) }
        XCTAssertEqual(kinds[21], .vscode)
    }
}
