import XCTest
@testable import RamCleanerCore

final class SimulatorActivityTests: XCTestCase {
    private let services = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A/Resources/"

    private func sample(_ pid: Int32, parent: Int32 = 1, _ path: String, cpuSeconds: Double = 0,
                        start: UInt64 = 1_000) -> ProcessSample {
        ProcessSample(pid: pid, parentPID: parent, residentBytes: 1, name: "x", path: path, startSeconds: start,
                      cpuNanoseconds: UInt64(cpuSeconds * 1_000_000_000))
    }

    private func device(_ id: String, pid: Int32, start: UInt64 = 1_000) -> SimulatorDevice {
        SimulatorDevice(id: id, name: id, runtime: "iOS 27.3", deviceSetPath: "/tmp",
                        root: sample(pid, "/runtime/launchd_sim", start: start), memoryBytes: 0, processCount: 0)
    }

    private func app(_ id: String, parent: Int32 = 10, cpuSeconds: Double) -> ProcessSample {
        sample(50, parent: parent, "/Devices/\(id)/data/Containers/Bundle/Application/A/Runner.app/Runner",
               cpuSeconds: cpuSeconds)
    }

    /// Runs scans every 5 seconds and returns the last result.
    private func run(_ devices: [SimulatorDevice], seconds: Int, tracker: inout SimulatorActivityTracker, from start: Int = 0,
                     front: Bool = false, gpu: ((Double) -> [Int32: UInt64])? = nil,
                     samples: (Double) -> [ProcessSample]) -> [String: SimulatorActivity] {
        var last: [String: SimulatorActivity] = [:]
        for time in stride(from: Double(start), through: Double(start + seconds), by: 5) {
            last = tracker.update(devices: devices, samples: samples(time), gpuNanoseconds: gpu?(time),
                                  simulatorAppInFront: front, now: time)
        }
        return last
    }

    func testBusyAppIsInUseThenBecomesIdle() throws {
        var tracker = SimulatorActivityTracker()
        let devices = [device("A", pid: 10)]
        let busy = try XCTUnwrap(run(devices, seconds: 30, tracker: &tracker) { [self.app("A", cpuSeconds: $0 * 0.5)] }["A"])
        XCTAssertEqual(busy.state, .inUse)
        XCTAssertEqual(busy.appCPUPercent, 50, accuracy: 0.1)
        XCTAssertEqual(busy.label, "In use · Runner 50% CPU")
        // The app stays open at 1% CPU.
        let quiet = { (time: Double) in [self.app("A", cpuSeconds: 15 + (time - 30) * 0.01)] }
        XCTAssertEqual(run(devices, seconds: 50, tracker: &tracker, from: 35, samples: quiet)["A"]?.state, .inUse)
        let idle = try XCTUnwrap(run(devices, seconds: 120, tracker: &tracker, from: 90, samples: quiet)["A"])
        XCTAssertEqual(idle.state, .idle)
        XCTAssertEqual(idle.idleSeconds, 180)
        XCTAssertEqual(idle.label, "Idle ~3m")
    }

    func testBackgroundServicesDoNotCountAsUse() {
        var tracker = SimulatorActivityTracker()
        let devices = [device("A", pid: 10)]
        let samples = { (time: Double) in [self.sample(11, parent: 10, "/runtime/amsengagementd", cpuSeconds: time * 0.9)] }
        XCTAssertEqual(run(devices, seconds: 55, tracker: &tracker, samples: samples)["A"]?.state, .learning)
        XCTAssertEqual(run(devices, seconds: 5, tracker: &tracker, from: 60, samples: samples)["A"]?.state, .idle)
    }

    func testDrawingCountsOnlyForTheDeviceBootedWithItsRenderService() {
        var tracker = SimulatorActivityTracker()
        let devices = [device("A", pid: 10), device("B", pid: 20, start: 5_000)]
        let samples = { (_: Double) in [self.sample(9, self.services + "SimMetalHost"),
                                        self.sample(19, self.services + "SimMetalHost", start: 5_001)] }
        let result = run(devices, seconds: 90, tracker: &tracker, gpu: { [9: UInt64($0 * 5e7), 19: 0] }, samples: samples)
        XCTAssertEqual(result["A"]?.state, .inUse)
        XCTAssertEqual(result["A"]?.gpuPercent ?? 0, 5, accuracy: 0.1)
        XCTAssertEqual(result["A"]?.reason, "screen updating")
        XCTAssertEqual(result["B"]?.state, .idle)
    }

    func testUnmatchedRenderServiceKeepsEveryDeviceInUseWithoutGPUCounters() {
        var tracker = SimulatorActivityTracker()
        let devices = [device("A", pid: 10), device("B", pid: 20, start: 5_000)]
        let result = run(devices, seconds: 90, tracker: &tracker) {
            [self.sample(9, self.services + "SimRenderServer", cpuSeconds: $0 * 0.1, start: 9_000)]
        }
        XCTAssertEqual(result["A"]?.state, .inUse)
        XCTAssertEqual(result["B"]?.state, .inUse)
        XCTAssertNil(result["A"]?.gpuPercent)
    }

    func testPausedDebuggerAndFrontWindowCountAsUse() {
        var tracker = SimulatorActivityTracker()
        let devices = [device("A", pid: 10)]
        let paused = run(devices, seconds: 90, tracker: &tracker) { _ in
            [self.sample(40, "/Applications/Xcode.app/x/debugserver"), self.app("A", parent: 40, cpuSeconds: 1)]
        }
        XCTAssertEqual(paused["A"]?.reason, "debugger attached")
        var other = SimulatorActivityTracker()
        XCTAssertEqual(run(devices, seconds: 90, tracker: &other, front: true) { _ in [] }["A"]?.state, .inUse)
    }

    func testBriefWidgetRedrawsAreNotUse() {
        var tracker = SimulatorActivityTracker()
        // One 5-second window at 2.7% GPU every 40 seconds, as measured on an unused home screen.
        let gpu = { (time: Double) -> [Int32: UInt64] in [9: UInt64((time / 40).rounded(.down) * 135_000_000)] }
        let result = run([device("A", pid: 10)], seconds: 180, tracker: &tracker, gpu: gpu) { _ in
            [self.sample(9, self.services + "SimMetalHost")]
        }
        XCTAssertEqual(result["A"]?.state, .idle)
        XCTAssertEqual(result["A"]?.idleSeconds, 180)
    }

    func testBusyDeviceWithoutInteractionBecomesUnattended() throws {
        var tracker = SimulatorActivityTracker()
        let devices = [device("A", pid: 10)]
        let animating = { (time: Double) in [self.app("A", cpuSeconds: time * 0.2)] }
        XCTAssertEqual(run(devices, seconds: 595, tracker: &tracker, samples: animating)["A"]?.state, .inUse)
        let left = try XCTUnwrap(run(devices, seconds: 900, tracker: &tracker, from: 600, samples: animating)["A"])
        XCTAssertEqual(left.state, .unattended)
        XCTAssertEqual(left.label, "Running unattended ~25m · Runner 20% CPU")
        XCTAssertTrue(left.summary.contains("no interaction seen for 25 minutes"))
        // Launching another app is interaction; a widget extension starting is not.
        let path = "/Devices/A/data/Containers/Bundle/Application/B/Other.app/"
        let widget = run(devices, seconds: 5, tracker: &tracker, from: 1_505) {
            animating($0) + [self.sample(60, parent: 10, path + "PlugIns/W.appex/W")]
        }
        XCTAssertEqual(widget["A"]?.state, .unattended)
        let launch = run(devices, seconds: 5, tracker: &tracker, from: 1_515) {
            animating($0) + [self.sample(61, parent: 10, path + "Other")]
        }
        XCTAssertEqual(launch["A"]?.state, .inUse)
    }

    func testUITestSessionKeepsOnlyItsDeviceInUse() {
        var tracker = SimulatorActivityTracker()
        let devices = [device("A", pid: 10), device("B", pid: 20)]
        let result = run(devices, seconds: 1_200, tracker: &tracker) { time in
            [self.app("A", cpuSeconds: time * 0.2), self.sample(12, parent: 10, "/runtime/usr/libexec/testmanagerd"),
             self.sample(51, parent: 20, "/Devices/B/data/Containers/Bundle/Application/A/Runner.app/Runner",
                         cpuSeconds: time * 0.2),
             self.sample(13, "/usr/libexec/testmanagerd")]
        }
        XCTAssertEqual(result["A"]?.state, .inUse)
        XCTAssertEqual(result["B"]?.state, .unattended)
    }

    func testOnlyIdleDevicesShutDownAutomaticallyAfterTenMinutes() throws {
        var tracker = SimulatorActivityTracker()
        let devices = [device("A", pid: 10)]
        let early = try XCTUnwrap(run(devices, seconds: 595, tracker: &tracker) { _ in [] }["A"])
        XCTAssertEqual(early.state, .idle)
        XCTAssertFalse(early.canAutoShutDown)
        XCTAssertEqual(early.autoShutdownNote, "auto shutdown at 10m")
        XCTAssertEqual(run(devices, seconds: 0, tracker: &tracker, from: 600) { _ in [] }["A"]?.canAutoShutDown, true)
        // Time asleep was not observed, so the count starts over.
        XCTAssertEqual(run(devices, seconds: 0, tracker: &tracker, from: 5_000) { _ in [] }["A"]?.canAutoShutDown, false)

        for state in [SimulatorActivity.State.learning, .inUse, .unattended] {
            let activity = SimulatorActivity(state: state, idleSeconds: 9_000, unattendedSeconds: 9_000,
                                             appCPUPercent: 0, gpuPercent: 0, reason: "")
            XCTAssertFalse(activity.canAutoShutDown)
            XCTAssertNil(activity.autoShutdownNote)
        }
    }

    func testAttachedToolsPreventAutomaticShutdown() throws {
        let still = app("A", cpuSeconds: 1)
        let tools = ["flutter run": sample(12, parent: 10, "/runtime/RuntimeRoot/usr/bin/log"),
                     "UI test": sample(12, parent: 10, "/runtime/usr/libexec/testmanagerd"),
                     "idb": sample(12, "/opt/homebrew/bin/idb_companion")]
        for (name, tool) in tools {
            var tracker = SimulatorActivityTracker()
            let attached = try XCTUnwrap(run([device("A", pid: 10)], seconds: 1_800, tracker: &tracker) { _ in [still, tool] }["A"])
            XCTAssertEqual(attached.state, .idle, name)
            XCTAssertFalse(attached.canAutoShutDown, name)
            XCTAssertEqual(attached.autoShutdownNote, "kept on for now", name)
            // Ten minutes after the tool detaches, the device may shut down.
            let after = { (_: Double) in [still] }
            XCTAssertEqual(run([device("A", pid: 10)], seconds: 590, tracker: &tracker, from: 1_805, samples: after)["A"]?.canAutoShutDown, false, name)
            XCTAssertEqual(run([device("A", pid: 10)], seconds: 0, tracker: &tracker, from: 2_400, samples: after)["A"]?.canAutoShutDown, true, name)
        }
        // The Mac's own log command is not a session on the device.
        var tracker = SimulatorActivityTracker()
        let host = run([device("A", pid: 10)], seconds: 600, tracker: &tracker) { _ in [self.sample(12, "/usr/bin/log")] }
        XCTAssertEqual(host["A"]?.canAutoShutDown, true)
    }

    func testSleepGapAndRebootStartOver() {
        var tracker = SimulatorActivityTracker()
        XCTAssertEqual(run([device("A", pid: 10)], seconds: 90, tracker: &tracker) { _ in [] }["A"]?.state, .idle)
        XCTAssertEqual(run([device("A", pid: 10)], seconds: 0, tracker: &tracker, from: 4_000) { _ in [] }["A"]?.state, .learning)
        XCTAssertEqual(run([device("A", pid: 10)], seconds: 60, tracker: &tracker, from: 4_005) { _ in [] }["A"]?.state, .idle)
        XCTAssertEqual(run([device("A", pid: 99)], seconds: 0, tracker: &tracker, from: 4_070) { _ in [] }["A"]?.state, .learning)
    }

    func testAdvisorReceivesObservedActivityOnlyOnceKnown() throws {
        func item(_ state: SimulatorActivity.State) throws -> AdvisorItem {
            var builder = AdvisorSnapshotBuilder()
            builder.addSimulator(device("A", pid: 10), canShutDown: true, activity: SimulatorActivity(
                state: state, idleSeconds: 725, unattendedSeconds: 1_500, appCPUPercent: 0.24, gpuPercent: 0, reason: ""))
            let memory = try XCTUnwrap(MemorySnapshot.read())
            return try XCTUnwrap(builder.build(memory: memory, foregroundApp: nil, foregroundProject: nil).0.items.first)
        }
        XCTAssertEqual(try item(.idle).idleMinutes, 12)
        XCTAssertEqual(try item(.idle).cpuPercent, 0.2)
        XCTAssertEqual(try item(.idle).context,
                       "iOS 27.3. Idle: no app activity, screen updates or debugging seen for 12 minutes.")
        XCTAssertNil(try item(.learning).idleMinutes)
        XCTAssertNil(try item(.learning).cpuPercent)
    }
}
