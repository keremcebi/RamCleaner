import XCTest
@testable import RamCleanerCore

final class ProcessMemoryHistoryTests: XCTestCase {
    func testOtherUsersAreMeasuredSeparatelyAndCannotInfluenceAppOwnership() {
        var history = ProcessMemoryHistory()
        let owned = ProcessSample(pid: 10, parentPID: 1, residentBytes: 100, name: "codex", path: "/tools/codex")
        let system = ProcessSample(pid: 11, parentPID: 10, residentBytes: 80, name: "service", path: "/sbin/service",
                                   footprintBytes: 50, ownerUID: getuid() == 0 ? 1 : 0)
        history.record(samples: [owned, system], now: 1)
        let segments = history.bars(now: 1)[0].segments
        XCTAssertEqual(segments.map(\.kind), [.aiAgents, .systemServices])
        XCTAssertEqual(segments.map(\.bytes), [100, 50])
        XCTAssertEqual(history.frames[0].totalBytes, 150)
    }

    private func sample(_ pid: Int32, bytes: UInt64, footprint: UInt64? = nil,
                        start: UInt64 = 100, parentPID: Int32 = 1, name: String = "worker",
                        path: String? = nil, coalition: UInt64? = nil) -> ProcessSample {
        ProcessSample(pid: pid, parentPID: parentPID, residentBytes: bytes, name: name, path: path ?? "/tools/\(name)",
                      startSeconds: start, footprintBytes: footprint, resourceCoalitionID: coalition)
    }

    func testRollingWindowRetainsPrecedingMeasurementToFillLeadingGap() {
        var history = ProcessMemoryHistory()
        let first = sample(10, bytes: 100)
        let second = sample(11, bytes: 200)
        history.record(samples: [first], now: 0)
        history.record(samples: [second], now: 10)
        history.record(samples: [second], now: 120)
        XCTAssertEqual(history.frames.map(\.time), [0, 10, 120])
        XCTAssertEqual(history.bars(now: 120).first?.sampleTime, 0)
        XCTAssertEqual(history.names[ProcessMemoryIdentity(second)], "worker")
        history.prune(now: 240)
        XCTAssertEqual(history.frames.map(\.time), [120])
        XCTAssertNil(history.names[ProcessMemoryIdentity(first)])
        XCTAssertEqual(history.bars(now: 240).count, 120)
        XCTAssertTrue(history.bars(now: 240).allSatisfy { $0.sampleTime == 120 })
    }

    func testRefreshBurstsReplaceSameSecondAndHistoryStaysBounded() {
        var history = ProcessMemoryHistory()
        history.record(samples: [sample(10, bytes: 100)], now: 0.1)
        history.record(samples: [sample(10, bytes: 200)], now: 0.9)
        XCTAssertEqual(history.frames.count, 1)
        XCTAssertEqual(history.frames[0].processes[0].bytes, 200)
        for second in 1...150 {
            history.record(samples: [sample(10, bytes: 300)], now: Double(second) + 0.1)
        }
        XCTAssertEqual(history.frames.count, 121)
        XCTAssertTrue(history.frames.dropFirst().allSatisfy { $0.time > 30.1 })
        XCTAssertEqual(history.bars(now: 150.1).count, 120)
    }

    func testFootprintFallbackStableStackOrderAndReusedPIDAreSeparate() {
        var history = ProcessMemoryHistory()
        let first = sample(10, bytes: 500, footprint: 100)
        let second = sample(11, bytes: 200)
        history.record(samples: [second, first], now: 1)
        XCTAssertEqual(history.frames[0].processes.map { $0.identity.pid }, [10, 11])
        XCTAssertEqual(history.frames[0].totalBytes, 300)
        let restarted = sample(10, bytes: 400, start: 200)
        history.record(samples: [second, restarted], now: 2)
        XCTAssertNotEqual(history.frames[0].processes[0].identity, history.frames[1].processes[0].identity)
        XCTAssertEqual(history.names.count, 3)
        history.record(samples: [sample(12, bytes: 600, footprint: 0)], now: 3)
        XCTAssertEqual(history.frames.last?.totalBytes, 0)
        history.record(samples: [second], now: 0)
        XCTAssertEqual(history.frames.count, 1)
        XCTAssertEqual(history.names.count, 1)
    }

    func testGapBarsCarryLatestSampleWithoutInventingMeasurementsOrBackfillingStartup() {
        var history = ProcessMemoryHistory()
        history.record(samples: [sample(10, bytes: 200 * 1_048_576)], now: 0.2)
        history.record(samples: [sample(10, bytes: 300 * 1_048_576)], now: 5.8)
        let bars = history.bars(now: 8.9)
        XCTAssertEqual(bars.map(\.time), Array(0...8).map(Double.init))
        XCTAssertEqual(bars.map(\.sampleTime), Array(repeating: 0.2, count: 5) + Array(repeating: 5.8, count: 4))
        XCTAssertEqual(bars[4].totalBytes, Double(200 * 1_048_576))
        XCTAssertEqual(bars[5].totalBytes, Double(300 * 1_048_576))
        XCTAssertEqual(history.frames.count, 2)
        XCTAssertTrue(history.bars(now: 4.9).allSatisfy { $0.sampleTime == 0.2 })
        history.record(samples: [], now: 10)
        XCTAssertEqual(history.bars(now: 11).last?.totalBytes, 0)
    }

    func testStacksKeepFixedOrderAndCombineSmallUnattributedProcesses() {
        let mb: UInt64 = 1_048_576
        var history = ProcessMemoryHistory()
        history.record(samples: [sample(10, bytes: 300 * mb), sample(11, bytes: 100 * mb),
                                 sample(12, bytes: 99 * mb), sample(13, bytes: 99 * mb),
                                 sample(14, bytes: 0), sample(15, bytes: mb),
                                 sample(16, bytes: 100 * mb), sample(17, bytes: 500 * mb, footprint: 50 * mb)], now: 1)
        let segments = history.bars(now: 1)[0].segments
        XCTAssertEqual(segments.map { $0.identity?.pid }, [10, 11, 16, nil])
        XCTAssertEqual(segments.map(\.bytes), [300 * mb, 100 * mb, 100 * mb, 249 * mb])
        XCTAssertEqual(segments[3].processCount, 5)
        XCTAssertEqual(history.bars(now: 1)[0].totalBytes, history.frames[0].totalBytes)
        history.record(samples: [sample(10, bytes: 100 * mb), sample(11, bytes: 400 * mb)], now: 2)
        XCTAssertEqual(history.bars(now: 2).last?.segments.map { $0.identity?.pid }, [10, 11])
    }

    func testAgentHostsAndDescendantsCombineAcrossThresholdWithoutDoubleCounting() {
        let mb: UInt64 = 1_048_576
        var history = ProcessMemoryHistory()
        // The nested Claude host belongs to the same combined group exactly once.
        history.record(samples: [sample(10, bytes: 300 * mb, name: "codex"),
                                 sample(11, bytes: 20 * mb, parentPID: 10),
                                 sample(12, bytes: 40 * mb, parentPID: 11),
                                 sample(13, bytes: 500 * mb, footprint: 50 * mb, parentPID: 10, name: "claude"),
                                 sample(14, bytes: 110 * mb, name: "claude"),
                                 sample(15, bytes: 10 * mb, parentPID: 14),
                                 sample(16, bytes: 90 * mb), sample(17, bytes: 200 * mb)], now: 1)
        let frame = history.frames[0]
        let segments = history.bars(now: 1)[0].segments
        XCTAssertEqual(segments.map(\.kind), [.aiAgents, .process(ProcessMemoryIdentity(sample(17, bytes: 200 * mb))), .other])
        XCTAssertEqual(segments.map(\.bytes), [530 * mb, 200 * mb, 90 * mb])
        XCTAssertEqual(segments.map(\.processCount), [6, 1, 1])
        XCTAssertEqual(history.bars(now: 1)[0].totalBytes, frame.totalBytes)
    }

    func testIndependentCodexCodeModeHostAndAppHelpersJoinAgentGroup() {
        let mb: UInt64 = 1_048_576
        var history = ProcessMemoryHistory()
        history.record(samples: [sample(10, bytes: 120 * mb, name: "codex-code-mode-host"),
                                 sample(11, bytes: 20 * mb, parentPID: 10),
                                 sample(12, bytes: 30 * mb,
                                        path: "/Applications/Codex.app/Contents/Frameworks/Codex Helper"),
                                 sample(13, bytes: 40 * mb, parentPID: 12),
                                 sample(14, bytes: 50 * mb, name: "codex-code-mode-host-extra"),
                                 sample(15, bytes: 60 * mb,
                                        path: "/Applications/OtherCodex.app/Contents/MacOS/helper")], now: 1)
        XCTAssertEqual(history.bars(now: 1)[0].segments.map(\.kind), [.aiAgents, .other])
        XCTAssertEqual(history.bars(now: 1)[0].segments.map(\.bytes), [210 * mb, 110 * mb])
        XCTAssertEqual(history.bars(now: 1)[0].segments.map(\.processCount), [4, 2])
        XCTAssertEqual(history.bars(now: 1)[0].totalBytes, history.frames[0].totalBytes)
    }

    func testAgentMembershipUsesEachSnapshotAndDoesNotFollowMissingOrCyclicParents() {
        let mb: UInt64 = 1_048_576
        var history = ProcessMemoryHistory()
        history.record(samples: [sample(10, bytes: 20 * mb, name: "codex"),
                                 sample(11, bytes: 30 * mb, parentPID: 10)], now: 1)
        history.record(samples: [sample(10, bytes: 20 * mb, start: 200),
                                 sample(11, bytes: 30 * mb, parentPID: 10),
                                 sample(12, bytes: 40 * mb, parentPID: 99),
                                 sample(13, bytes: 50 * mb, parentPID: 14),
                                 sample(14, bytes: 60 * mb, parentPID: 13)], now: 2)
        XCTAssertEqual(history.bars(now: 1)[0].segments.map(\.kind), [.aiAgents])
        XCTAssertEqual(history.bars(now: 2).last!.segments.map(\.kind), [.other])
        XCTAssertEqual(history.bars(now: 2).last!.segments[0].bytes, 200 * mb)
        XCTAssertEqual(history.bars(now: 2).last!.segments[0].processCount, 5)
        XCTAssertEqual(history.bars(now: 3).last?.segments.map(\.kind), [.other])
    }

    func testYouTubeMusicCombinesWebAppAndReparentedHelpersSeparatelyFromSafariAndAgents() {
        let mb: UInt64 = 1_048_576
        var history = ProcessMemoryHistory()
        let music = AppIdentity(pid: 10, name: "YT Music", bundlePath: "/Users/test/Applications/YT Music.app",
                                bundleIdentifier: "com.apple.Safari.WebApp.test")
        let safari = AppIdentity(pid: 20, name: "Safari", bundlePath: "/Applications/Safari.app",
                                 bundleIdentifier: "com.apple.Safari")
        let samples = [sample(10, bytes: 30 * mb, path: "/System/Web App.app/Contents/MacOS/Web App", coalition: 4811),
                       sample(11, bytes: 585 * mb, name: "com.apple.WebKit.WebContent", coalition: 4811),
                       sample(12, bytes: 105 * mb, name: "com.apple.WebKit.GPU", coalition: 4811),
                       sample(13, bytes: 20 * mb, name: "com.apple.WebKit.Networking", coalition: 4811),
                       sample(14, bytes: 10 * mb, parentPID: 10),
                       sample(20, bytes: 165 * mb, coalition: 1011),
                       sample(21, bytes: 200 * mb, name: "com.apple.WebKit.WebContent", coalition: 1011),
                       sample(22, bytes: 80 * mb, name: "com.apple.WebKit.WebContent"),
                       sample(30, bytes: 300 * mb, name: "codex"),
                       sample(31, bytes: 40 * mb, parentPID: 30)]
        history.record(samples: samples, apps: [music, safari], now: 1)
        let segments = history.bars(now: 1)[0].segments
        XCTAssertEqual(segments.map(\.kind), [.aiAgents, .youTubeMusic,
                                            .app(id: safari.bundlePath, name: "Safari"), .other])
        XCTAssertEqual(segments.map(\.bytes), [340 * mb, 750 * mb, 365 * mb, 80 * mb])
        XCTAssertEqual(segments.map(\.processCount), [2, 5, 2, 1])
        XCTAssertEqual(history.bars(now: 1)[0].totalBytes, history.frames[0].totalBytes)
    }

    func testYouTubeMusicStaysSeparateBelowThresholdAndMembershipUsesCurrentSnapshot() {
        let mb: UInt64 = 1_048_576
        var history = ProcessMemoryHistory()
        let root = sample(10, bytes: 10 * mb, footprint: 5 * mb,
                          path: "/Applications/YouTube Music.app/Contents/MacOS/YouTube Music")
        history.record(samples: [root, sample(11, bytes: 20 * mb, parentPID: 10),
                                 sample(12, bytes: 30 * mb, parentPID: 11), sample(13, bytes: 40 * mb)], now: 1)
        XCTAssertEqual(history.bars(now: 1)[0].segments.map(\.kind), [.youTubeMusic, .other])
        XCTAssertEqual(history.bars(now: 1)[0].segments.map(\.bytes), [55 * mb, 40 * mb])
        XCTAssertEqual(history.bars(now: 1)[0].segments.map(\.processCount), [3, 1])
        history.record(samples: [sample(10, bytes: 10 * mb, start: 200),
                                 sample(11, bytes: 20 * mb, parentPID: 10),
                                 sample(12, bytes: 30 * mb, parentPID: 99),
                                 sample(13, bytes: 40 * mb, parentPID: 14),
                                 sample(14, bytes: 50 * mb, parentPID: 13)], now: 2)
        XCTAssertEqual(history.bars(now: 2).last!.segments.map(\.kind), [.other])
        XCTAssertEqual(history.bars(now: 2).last!.segments[0].processCount, 5)
        XCTAssertEqual(history.frames[1].totalBytes, Double(150 * mb))
    }

    func testYouTubeMusicDoesNotClaimAmbiguousOrZeroCoalitionsOrAnotherApp() {
        let mb: UInt64 = 1_048_576
        let music = AppIdentity(pid: 10, name: "YT Music", bundlePath: "/YT Music.app", bundleIdentifier: nil)
        let otherApp = AppIdentity(pid: 20, name: "Another web app", bundlePath: "/Another.app", bundleIdentifier: nil)
        var history = ProcessMemoryHistory()
        for coalition: UInt64 in [0, 123] {
            history.record(samples: [sample(10, bytes: 10 * mb, coalition: coalition),
                                     sample(11, bytes: 20 * mb, coalition: coalition),
                                     sample(20, bytes: 30 * mb, parentPID: 10, coalition: coalition),
                                     sample(21, bytes: 40 * mb, parentPID: 20, coalition: coalition)],
                           apps: [music, otherApp], now: Double(coalition))
            XCTAssertEqual(history.bars(now: Double(coalition)).last?.segments.map(\.kind), [.youTubeMusic, .other])
            XCTAssertEqual(history.bars(now: Double(coalition)).last?.segments.map(\.bytes), [10 * mb, 90 * mb])
        }
    }
}
