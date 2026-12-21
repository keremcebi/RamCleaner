import XCTest
import Darwin
@testable import RamCleanerCore

final class DevelopmentProcessTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_790_844_850)
    private let header = "2026-10-01T11:54:13.540+0300 [DEBUG] [DaemonMain] Starting daemon"
    private func idle(_ time: String = "11:55:00.000") -> String {
        "2026-10-01T\(time)+0300 [INFO] [org.gradle.launcher.daemon.server.DaemonRegistryUpdater] Marking the daemon as idle, address: localhost"
    }
    private func build(_ time: String = "11:56:00.000") -> String {
        "2026-10-01T\(time)+0300 [INFO] [org.gradle.launcher.daemon.server.DefaultIncomingConnectionHandler] Received command: Build{id=test, currentDir=/test/android}."
    }
    private func sample(path: String = "/jdk/bin/java", startSeconds: UInt64 = 1_790_844_850) -> ProcessSample {
        ProcessSample(pid: 123, parentPID: 1, residentBytes: 100, name: "java", path: path,
                      startSeconds: startSeconds, listeningPorts: [58101], footprintBytes: 512 * 1_048_576,
                      cpuNanoseconds: 0, diskReadBytes: 0, diskWrittenBytes: 0)
    }
    private func inspection(log: GradleInspection?, sample: ProcessSample? = nil,
                            arguments: [String] = ["java", "org.gradle.launcher.daemon.bootstrap.GradleDaemon", "8.14"]) -> ProcessInspection {
        ProcessInspection(inspectedAt: start.addingTimeInterval(600),
                          process: .init(sample: sample ?? self.sample(), arguments: arguments, workingDirectory: nil),
                          ancestors: [], gradle: log, notes: [])
    }
    private func entry(_ status: DevelopmentProcessActivity?, sample: ProcessSample? = nil) -> ProcessEntry {
        ProcessEntry(sample: sample ?? self.sample(), category: .other, title: "java", context: "",
                     canStop: true, developmentActivity: status)
    }
    private func parse(_ tail: String, head: String? = nil, complete: Bool = true) throws -> GradleInspection {
        try XCTUnwrap(GradleInspection.parse(head: head ?? header, tail: tail,
            logPath: "/test/log", processStart: start, stateWindowComplete: complete))
    }

    func testIdleGradleWithCommandListenerBecomesEligibleButOrdinaryJavaDoesNot() throws {
        let report = try parse(build("11:54:15.000") + "\n" + idle())
        let status = try XCTUnwrap(DevelopmentProcessBridge.activity(from: inspection(log: report)))
        let daemon = entry(status)
        XCTAssertNotNil(daemon.cleanupSafetyReason)
        XCTAssertTrue(daemon.canManuallyStopGradle)
        // Explicit manual stop remains available when generic activity thresholds fail.
        XCTAssertFalse(AssistantRanking.rank(entries: [daemon], activity: [123: .init(
            idleSeconds: 0, cpuPercent: 0, reliable: true, reason: "Disk activity")],
            protectedPIDs: [], thresholds: .init())[0].eligible)
        let quiet = [Int32(123): ProcessActivity(idleSeconds: 600, cpuPercent: 0, reliable: true, reason: "quiet")]
        XCTAssertTrue(AssistantRanking.rank(entries: [daemon], activity: quiet,
                                           protectedPIDs: [], thresholds: .init())[0].eligible)
        XCTAssertFalse(AssistantRanking.rank(entries: [daemon], activity: quiet,
                                            protectedPIDs: [123], thresholds: .init())[0].eligible)
        XCTAssertFalse(AssistantRanking.rank(entries: [daemon], activity: [123: .init(
            idleSeconds: 600, cpuPercent: 3, reliable: true, reason: "busy")],
            protectedPIDs: [], thresholds: .init())[0].eligible)
        XCTAssertNil(entry(nil).cleanupSafetyReason)
        XCTAssertNil(DevelopmentProcessBridge.activity(from: inspection(log: report, arguments: ["java", "-jar", "server.jar"])))
    }

    func testNewBuildBusyEventAndMissingLogsRejectIdleEvenWithQuietCounters() throws {
        let busy = "2026-10-01T11:56:00.000+0300 [INFO] [org.gradle.launcher.daemon.server.DaemonRegistryUpdater] Marking the daemon as busy, address: localhost"
        for report in [try parse(idle() + "\n" + build()), try parse(idle() + "\n" + busy), nil] {
            let status = try XCTUnwrap(DevelopmentProcessBridge.activity(from: inspection(log: report)))
            XCTAssertTrue(status.blocksCleanup)
            XCTAssertNil(entry(status).cleanupSafetyReason)
            XCTAssertFalse(entry(status).canManuallyStopGradle)
        }
        XCTAssertNil(try parse("BUILD SUCCESSFUL\n" + idle().dropFirst(29)).daemonIdleSince)
        // Header idle must not survive an omitted middle window where a build could have started.
        XCTAssertNil(try parse("2026-10-01T11:57:00.000+0300 [DEBUG] Lock acquired",
            head: header + "\n" + idle(), complete: false).daemonIdleSince)
        XCTAssertNotNil(try parse(idle("11:57:00.000"), head: header + "\n" + build(), complete: false).daemonIdleSince)
        XCTAssertNil(GradleInspection.parse(head: header, tail: idle(), logPath: "/test/log",
                                           processStart: start.addingTimeInterval(300)))
    }

    func testBusyWinsTimestampTiesAndFutureIdleCannotAuthorizeCleanup() throws {
        XCTAssertNil(try parse(build("11:55:00.000") + "\n" + idle()).daemonIdleSince)
        XCTAssertNil(try parse(idle() + "\n" + build("11:55:00.000")).daemonIdleSince)
        let future = try parse(idle("12:55:00.000"))
        XCTAssertNil(DevelopmentProcessBridge.activity(from: inspection(log: future))?.idleSince)
    }

    func testGradleNeedsTenSecondsOfIdleAndLabelShowsDuration() throws {
        // inspection() samples at start + 600s = 12:04:10 local log time.
        let recent = try parse(idle("12:04:02.000"))
        XCTAssertNil(DevelopmentProcessBridge.activity(from: inspection(log: recent))?.idleSince)
        XCTAssertFalse(entry(DevelopmentProcessBridge.activity(from: inspection(log: recent))).canManuallyStopGradle)
        let settled = try parse(idle("12:04:00.000"))
        let status = try XCTUnwrap(DevelopmentProcessBridge.activity(from: inspection(log: settled)))
        let since = try XCTUnwrap(status.idleSince)
        XCTAssertTrue(entry(status).canManuallyStopGradle)
        XCTAssertEqual(status.label(now: since.addingTimeInterval(42)), "Gradle idle for 42s")
        XCTAssertEqual(status.label(now: since.addingTimeInterval(12 * 60 + 5)), "Gradle idle for 12m")
        XCTAssertEqual(status.label(now: since.addingTimeInterval(3 * 3600 + 300)), "Gradle idle for 3h 5m")
        XCTAssertEqual(status.label(now: since.addingTimeInterval(50 * 3600)), "Gradle idle for 2d 2h")
    }

    func testOldIdleStateSurvivesRegistryNoiseAndChunkBoundariesButNotANewerBuild() {
        let newerNoise = "2026-10-01T12:30:00.000+0300 [DEBUG] Lock acquired\n"
        let event = idle() + "\n"
        let split = event.index(event.startIndex, offsetBy: event.count / 2)
        let chunks = [newerNoise, String(event[split...]), "older noise\n" + String(event[..<split])]
        let state = GradleInspection.stateInBackwardChunks(AnySequence(chunks), processStart: start)
        XCTAssertEqual(state?.idle, true)
        let busy = GradleInspection.stateInBackwardChunks(AnySequence([newerNoise + build() + "\n"] + chunks), processStart: start)
        XCTAssertEqual(busy?.idle, false)
        XCTAssertNil(GradleInspection.stateInBackwardChunks(AnySequence([newerNoise]), processStart: start))
    }

    func testBuildBetweenSamplesResetsIdleAndRestartNeverInheritsEvidence() throws {
        let first = entry(DevelopmentProcessBridge.activity(from: inspection(log: try parse(idle()))))
        let later = entry(DevelopmentProcessBridge.activity(from: inspection(log: try parse(idle("11:56:00.000")))))
        var tracker = DevelopmentIdleTracker()
        XCTAssertEqual(tracker.update(entries: [first]), [123])
        XCTAssertTrue(tracker.update(entries: [first]).isEmpty)
        XCTAssertEqual(tracker.update(entries: [later]), [123])
        let busy = entry(DevelopmentProcessBridge.activity(from: inspection(log: nil)))
        XCTAssertEqual(tracker.update(entries: [busy]), [123])
        XCTAssertEqual(tracker.update(entries: [later]), [123])
        XCTAssertTrue(tracker.update(entries: []).isEmpty)
        XCTAssertEqual(tracker.update(entries: [later]), [123])
        let restarted = entry(first.developmentActivity, sample: sample(startSeconds: 1_790_844_851))
        XCTAssertEqual(tracker.update(entries: [restarted]), [123])
    }

    func testOnlyIdentifiedHeadlessAndroidEmulatorGetsManualStopAndNeverAutomation() throws {
        let emulator = sample(path: "/Users/test/Library/Android/sdk/emulator/qemu/darwin-aarch64/qemu-system-aarch64-headless")
        let arguments = [emulator.path, "-avd", "SharpenBodyGPUReview", "-no-window"]
        let status = try XCTUnwrap(DevelopmentProcessBridge.activity(from: inspection(log: nil, sample: emulator, arguments: arguments)))
        let target = entry(status, sample: emulator)
        XCTAssertTrue(target.canManuallyStopEmulator)
        XCTAssertEqual(status.deviceName, "SharpenBodyGPUReview")
        XCTAssertNil(target.cleanupSafetyReason)
        let ranking = AssistantRanking.rank(entries: [target], activity: [123: .init(
            idleSeconds: 86_400, cpuPercent: 0, reliable: true, reason: "quiet")],
            protectedPIDs: [], thresholds: .init())
        XCTAssertFalse(ranking[0].eligible)
        XCTAssertFalse(ranking[0].cleanupAllowed)
        let historical = HistoricalProcess(ranking[0], protectedPIDs: [], grant: nil)
        XCTAssertEqual(historical.executable, "qemu-system-aarch64-headless")
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(historical), as: UTF8.self).contains("SharpenBodyGPUReview"))
        XCTAssertEqual(DevelopmentProcessBridge.requestIdleStop(target), EBUSY)
        XCTAssertNil(DevelopmentProcessBridge.activity(from: inspection(log: nil, sample: emulator,
            arguments: Array(arguments.dropLast()))))
        let ordinaryQEMU = sample(path: "/opt/homebrew/bin/qemu-system-aarch64-headless")
        XCTAssertNil(DevelopmentProcessBridge.activity(from: inspection(log: nil, sample: ordinaryQEMU, arguments: arguments)))
    }

    func testSignalBoundaryRejectsABuildThatFinishedAfterTheLatestSample() {
        let sampled = DevelopmentProcessActivity(kind: .gradleDaemon, idleSince: start, deviceName: nil)
        let same = DevelopmentProcessActivity(kind: .gradleDaemon, idleSince: start, deviceName: nil)
        let finishedAgain = DevelopmentProcessActivity(kind: .gradleDaemon, idleSince: start.addingTimeInterval(1), deviceName: nil)
        let busy = DevelopmentProcessActivity(kind: .gradleDaemon, idleSince: nil, deviceName: nil)
        XCTAssertTrue(DevelopmentProcessBridge.matchesIdleEvidence(sampled, same))
        XCTAssertFalse(DevelopmentProcessBridge.matchesIdleEvidence(sampled, finishedAgain))
        XCTAssertFalse(DevelopmentProcessBridge.matchesIdleEvidence(sampled, busy))
        XCTAssertFalse(DevelopmentProcessBridge.matchesIdleEvidence(busy, busy))
    }

    func testStaleDevelopmentEvidenceCannotSignalAnUnrelatedLiveProcess() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sleep")
        child.arguments = ["30"]
        try child.run()
        defer { if child.isRunning { child.terminate() }; child.waitUntilExit() }
        var live: ProcessSample?
        for _ in 0..<100 {
            live = ProcessSample.readAll()?.first { $0.pid == child.processIdentifier && $0.path == "/bin/sleep" }
            if live != nil { break }
            Thread.sleep(forTimeInterval: 0.01)
        }
        let actual = try XCTUnwrap(live)
        let fakeDaemon = entry(.init(kind: .gradleDaemon, idleSince: start, deviceName: nil), sample: actual)
        XCTAssertEqual(DevelopmentProcessBridge.requestIdleStop(fakeDaemon), EBUSY)
        XCTAssertEqual(DevelopmentProcessBridge.requestGradleStop(fakeDaemon), EBUSY)
        let fakeEmulator = entry(.init(kind: .headlessAndroidEmulator, idleSince: nil, deviceName: "test"), sample: actual)
        XCTAssertEqual(DevelopmentProcessBridge.requestEmulatorStop(fakeEmulator), EBUSY)
        XCTAssertEqual(actual.terminationStatus(), 0)
        XCTAssertTrue(child.isRunning)
    }

    private func hubInspection(ancestors: [ProcessLaunchDetails]) -> (ProcessSample, ProcessInspection) {
        let hub = ProcessSample(pid: 123, parentPID: ancestors.first?.sample.pid ?? 1, residentBytes: 100, name: "agy",
                                path: "/Users/test/.gemini/bin/agy", startSeconds: 1_790_844_850, listeningPorts: [61040],
                                footprintBytes: 128 * 1_048_576, cpuNanoseconds: 0, diskReadBytes: 0, diskWrittenBytes: 0)
        let arguments = [hub.path, "--hub", "--hub-port=61040", "--app_data_dir=antigravity", "--add-dir=/Users/test/Dev/RamCleaner"]
        return (hub, ProcessInspection(inspectedAt: start, process: .init(sample: hub, arguments: arguments, workingDirectory: nil),
                                       ancestors: ancestors, gradle: nil, notes: []))
    }

    func testAntigravityHubOwnedByEditorIsBlockedBecauseItRestarts() throws {
        let helper = ProcessSample(pid: 433, parentPID: 99, residentBytes: 100, name: "Code Helper (Plugin)",
            path: "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Plugin).app/Contents/MacOS/Code Helper (Plugin)",
            startSeconds: 1_790_000_000, listeningPorts: [])
        let (hub, inspection) = hubInspection(ancestors: [.init(sample: helper, arguments: [], workingDirectory: nil)])
        let status = try XCTUnwrap(DevelopmentProcessBridge.activity(from: inspection))
        XCTAssertEqual(status.kind, .antigravityHub)
        XCTAssertEqual(status.project, "RamCleaner")
        XCTAssertEqual(status.hostApp, "VS Code")
        XCTAssertTrue(status.blocksCleanup)
        XCTAssertTrue(status.explanation.contains("starts it again"))
        let target = ProcessEntry(sample: hub, category: .localhost, title: "Antigravity hub", context: "",
                                  canStop: true, developmentActivity: status)
        XCTAssertFalse(target.canManuallyStopLocalhost)
        XCTAssertNil(target.cleanupSafetyReason)
    }

    func testOrphanedAntigravityHubGetsStopServer() throws {
        let (hub, inspection) = hubInspection(ancestors: [])
        let status = try XCTUnwrap(DevelopmentProcessBridge.activity(from: inspection))
        XCTAssertNil(status.hostApp)
        XCTAssertFalse(status.blocksCleanup)
        XCTAssertTrue(status.isOrphanedAntigravityHub)
        XCTAssertEqual(status.label(now: start), "RamCleaner · editor closed · leftover")
        let target = ProcessEntry(sample: hub, category: .localhost, title: "Antigravity hub", context: "",
                                  canStop: true, developmentActivity: status)
        XCTAssertTrue(target.canManuallyStopLocalhost)
    }

    func testAgyWithoutHubFlagIsNotAHub() {
        let (hub, _) = hubInspection(ancestors: [])
        let plain = ProcessInspection(inspectedAt: start, process: .init(sample: hub, arguments: [hub.path, "chat"], workingDirectory: nil),
                                      ancestors: [], gradle: nil, notes: [])
        XCTAssertNil(DevelopmentProcessBridge.activity(from: plain))
    }
}
