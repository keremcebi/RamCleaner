import AppKit
import RamCleanerCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private let monitor = MemoryMonitor()
    private var statusItem: NSStatusItem!
    private var popover: NSPopover?
    private weak var releasedController: NSViewController?

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !monitor.diagnosticMode else { return .terminateNow }
        Task {
            await monitor.finishHistory()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            button.image = MenuBarIcon.image(for: nil)
            button.imagePosition = .imageLeading
            // The menu bar's appearance can differ from the app's. Let AppKit
            // choose the text and template icon colors; pressure uses a red image.
            button.contentTintColor = nil
            button.target = self
            button.action = #selector(togglePopover)
            button.toolTip = "RamCleaner — reading memory"
        }
        monitor.onUpdate = { [weak self] in
            self?.updateStatus()
            (self?.popover?.contentViewController as? PopoverController)?.update()
        }
        monitor.assistant.onRecommendation = { [weak self] opportunity in
            self?.showRecommendation(opportunity)
        }
        monitor.start()
        if !monitor.diagnosticMode, AgentBridgeInstaller.automaticallyEnabled {
            Task {
                let result = await AgentBridgeInstaller.run(disable: false)
                if !result.succeeded {
                    monitor.actionMessage = "AI chat bridge setup failed: \(result.message)"
                }
            }
        }
        if CommandLine.arguments.contains("--memory-profile") { profileMemory(); return }
        if CommandLine.arguments.contains("--smoke-test") {
            guard ProcessMemoryChart.validateInteraction() else {
                fputs("Grouped memory chart legend or historical process breakdown failed.\n", stderr)
                exit(1)
            }
            guard AssistantState.validateBehavior() else {
                fputs("Assistant permission, foreground, or recommendation integration failed.\n", stderr)
                exit(1)
            }
            let controller = preparePopover().contentViewController!
            _ = controller.view
            monitor.setVisible(true)
            // Construct the real AppKit view and collect data, then exit without leaving a process.
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                guard self.monitor.snapshot != nil, !self.monitor.processReadFailed else { exit(1) }
                if let index = CommandLine.arguments.firstIndex(of: "--advisor-dump"),
                   CommandLine.arguments.indices.contains(index + 1) {
                    // Give activity sampling time to produce idle estimates before capturing.
                    DispatchQueue.main.asyncAfter(deadline: .now() + 45) {
                        do { try self.monitor.writeAdvisorRequest(to: URL(fileURLWithPath: CommandLine.arguments[index + 1])) }
                        catch { fputs("Could not write advisor request.\n", stderr); exit(1) }
                        NSApp.terminate(nil)
                    }
                    return
                }
                guard (self.popover?.contentViewController as? PopoverController)?.validateNavigation() == true else {
                    fputs("Assistant paging/ranking navigation failed.\n", stderr)
                    exit(1)
                }
                if let controller = self.popover?.contentViewController as? PopoverController {
                    for entry in self.monitor.manualGradleDaemons + self.monitor.manualEmulators + self.monitor.manualLocalhosts +
                        self.monitor.manualDevelopmentTools
                        where self.monitor.canStopGradle(entry) || self.monitor.canStopEmulator(entry) ||
                            self.monitor.canStopLocalhost(entry) || self.monitor.canStopDevelopmentTool(entry) {
                        guard controller.exerciseDevelopmentStop(pid: entry.id, sendStop: false) != nil else {
                            fputs("Development Stop button visibility or click tracking failed.\n", stderr)
                            exit(1)
                        }
                        print("Verified manual Stop button for PID \(entry.id).")
                    }
                }
                if let index = CommandLine.arguments.firstIndex(of: "--smoke-stop-pid") {
                    guard CommandLine.arguments.indices.contains(index + 1),
                          let pid = Int32(CommandLine.arguments[index + 1]),
                          let controller = self.popover?.contentViewController as? PopoverController,
                          let sample = controller.exerciseDevelopmentStop(pid: pid) else {
                        fputs("Development stop button failed to dispatch.\n", stderr)
                        exit(1)
                    }
                    Task { @MainActor in
                        for _ in 0..<100 {
                            if sample.terminationStatus() == ESRCH {
                                print("Development stop button dispatched and PID \(pid) exited.")
                                NSApp.terminate(nil)
                                return
                            }
                            try? await Task.sleep(nanoseconds: 250_000_000)
                        }
                        fputs("Development stop did not confirm exit: \(self.monitor.actionMessage ?? "unknown").\n", stderr)
                        exit(1)
                    }
                    return
                }
                if let index = CommandLine.arguments.firstIndex(of: "--smoke-stop-chat") {
                    guard CommandLine.arguments.indices.contains(index + 2),
                          let pid = Int32(CommandLine.arguments[index + 1]),
                          let controller = self.popover?.contentViewController as? PopoverController,
                          controller.exerciseAgentStop(pid: pid, chatID: CommandLine.arguments[index + 2]) else {
                        fputs("Agent Stop button failed to dispatch.\n", stderr)
                        exit(1)
                    }
                    Task { @MainActor in
                        for _ in 0..<120 {
                            if let succeeded = controller.agentStopDidSucceed {
                                guard succeeded else { fputs("Agent Stop failed.\n", stderr); exit(1) }
                                print("Agent Stop button confirmed for PID \(pid).")
                                NSApp.terminate(nil)
                                return
                            }
                            try? await Task.sleep(nanoseconds: 250_000_000)
                        }
                        fputs("Agent Stop did not complete.\n", stderr)
                        exit(1)
                    }
                    return
                }
                guard (self.popover?.contentViewController as? PopoverController)?.validateLayout() == true else {
                    fputs("Popover tabs or section layout failed.\n", stderr)
                    exit(1)
                }
                if let flagIndex = CommandLine.arguments.firstIndex(of: "--preview-image"),
                   CommandLine.arguments.indices.contains(flagIndex + 1) {
                    let controller = PopoverController(monitor: self.monitor)
                    let view = controller.view
                    if let index = CommandLine.arguments.firstIndex(of: "--preview-tab"),
                       CommandLine.arguments.indices.contains(index + 1),
                       !controller.selectTab(named: CommandLine.arguments[index + 1]) {
                        fputs("Unknown preview tab. Use memory, chats, or cleanup.\n", stderr)
                        exit(1)
                    }
                    let size = controller.preferredContentSize
                    let previewWindow = NSWindow(contentRect: NSRect(origin: NSPoint(x: -10000, y: -10000), size: size),
                                                 styleMask: .borderless, backing: .buffered, defer: false)
                    previewWindow.contentView = view
                    view.frame = NSRect(origin: .zero, size: size)
                    previewWindow.orderFront(nil)
                    view.layoutSubtreeIfNeeded()
                    view.displayIfNeeded()
                    guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { exit(1) }
                    view.cacheDisplay(in: view.bounds, to: bitmap)
                    guard
                          let png = bitmap.representation(using: .png, properties: [:]) else { exit(1) }
                    do { try png.write(to: URL(fileURLWithPath: CommandLine.arguments[flagIndex + 1])) }
                    catch { fputs("Could not write preview image.\n", stderr); exit(1) }
                }
                if let index = CommandLine.arguments.firstIndex(of: "--inspection-preview"),
                   CommandLine.arguments.indices.contains(index + 1) {
                    let samples = ProcessSample.readAll() ?? []
                    let pidIndex = CommandLine.arguments.firstIndex(of: "--inspection-pid")
                    let pid = pidIndex.flatMap { CommandLine.arguments.indices.contains($0 + 1) ? Int32(CommandLine.arguments[$0 + 1]) : nil }
                    guard let sample = samples.first(where: { pid == nil ? ($0.footprintBytes ?? $0.residentBytes) > ProcessInventory.highMemoryThresholdBytes : $0.pid == pid }) else { exit(1) }
                    do {
                        try ProcessInspectionController.writePreview(sample: sample,
                            to: URL(fileURLWithPath: CommandLine.arguments[index + 1]))
                    } catch { fputs("Could not render inspection: \(error.localizedDescription)\n", stderr); exit(1) }
                }
                let groups = self.monitor.processMemoryHistory.bars(now: ProcessInfo.processInfo.systemUptime).last?.segments ?? []
                let quittable = groups.compactMap { segment -> String? in
                    let apps = self.monitor.runningApps(among: Set(segment.members.map(\.identity)))
                    let helpers = self.monitor.leftoverXcodeHelpers(among: Set(segment.members.map(\.identity)))
                    guard !apps.isEmpty || !helpers.isEmpty else { return nil }
                    return segment.kind.title + " → " + (apps.map {
                        $0.app.name + (self.monitor.quitBlockReason(for: $0) == nil ? "" : " (blocked)")
                    } + helpers.map { "helper " + URL(fileURLWithPath: $0.path).lastPathComponent }).joined(separator: ", ")
                }
                print("Chart groups with Quit: " + (quittable.isEmpty ? "none" : quittable.joined(separator: "; ")))
                print("UI smoke test passed; \(self.monitor.apps.count) app groups and \(self.monitor.processes.count) individual processes sampled.")
                NSApp.terminate(nil)
            }
        }
    }

    private func updateStatus() {
        guard let button = statusItem.button else { return }
        guard monitor.error == nil, let value = monitor.snapshot else {
            button.image = MenuBarIcon.image(for: nil)
            button.title = " —"
            button.toolTip = "RamCleaner — memory readings unavailable"
            return
        }
        button.image = MenuBarIcon.image(for: value.pressure)
        button.title = " \(MemoryFormatting.bytes(value.used))"
        button.font = .monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        button.toolTip = "\(value.pressure.title) · \(MemoryFormatting.bytes(value.used)) of \(MemoryFormatting.bytes(value.total)) used (estimate)"
        if let historyError = monitor.historyError { button.toolTip! += "\nHistory is not saving: \(historyError)" }
    }

    @objc private func togglePopover() {
        if let popover, popover.isShown { popover.performClose(nil); return }
        guard let button = statusItem.button else { return }
        let popover = preparePopover()
        monitor.setVisible(true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        popover.contentViewController?.view.window?.makeKey()
    }

    private func preparePopover() -> NSPopover {
        if let popover { return popover }
        let panel = NSPopover()
        panel.behavior = .transient
        panel.delegate = self
        panel.contentViewController = PopoverController(monitor: monitor, screen: statusItem.button?.window?.screen)
        popover = panel
        return panel
    }

    func popoverDidClose(_ notification: Notification) {
        guard let closed = notification.object as? NSPopover, closed === popover else { return }
        releasePanel()
    }

    private func showRecommendation(_ opportunity: OptimizationOpportunity) {
        guard !monitor.isVisible, let button = statusItem.button else { return }
        monitor.actionMessage = "Review \(opportunity.entry.category.rawValue) PID \(opportunity.id): \(opportunity.activity.idleLabel), \(MemoryFormatting.bytes(opportunity.entry.memoryBytes))."
        let panel = preparePopover()
        (panel.contentViewController as? PopoverController)?.selectAssistant(processID: opportunity.id)
        monitor.setVisible(true)
        // Display a recommendation without taking keyboard focus from the user's work.
        panel.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    private func releasePanel() {
        (popover?.contentViewController as? PopoverController)?.prepareForClose()
        if let controller = popover?.contentViewController { releasedController = controller }
        popover?.contentViewController = nil
        popover = nil
        monitor.setVisible(false)
    }

    private func profileMemory() {
        var samples: [[String: Any]] = []
        func record(_ phase: String) {
            if phase.hasPrefix("idle") {
                guard self.popover == nil, self.releasedController == nil else {
                    fputs("A hidden panel was retained at \(phase): popover=\(self.popover != nil), controller=\(self.releasedController != nil).\n", stderr)
                    exit(1)
                }
            }
            guard !self.monitor.processReadFailed, self.monitor.lastAppUpdate != nil else {
                fputs("Background process monitoring did not produce a snapshot.\n", stderr)
                exit(1)
            }
            guard let memory = OwnMemoryUsage.read() else { exit(1) }
            samples.append(["phase": phase, "residentBytes": memory.residentBytes,
                            "footprintBytes": memory.footprintBytes,
                            "processCount": self.monitor.processes.count,
                            "appCount": self.monitor.apps.count])
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            record("idle-before-panel")
            self.togglePopover()
            DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                record("panel-open")
                self.popover?.performClose(nil)
                self.releasePanel()
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
                    record("idle-after-panel")
                    // Repeat opens to detect retained panels, then verify a closed-panel timer scan.
                    self.togglePopover()
                    DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                        self.popover?.performClose(nil)
                        self.releasePanel()
                        let closedAt = Date()
                        DispatchQueue.main.asyncAfter(deadline: .now() + 14) {
                            // The timer starts during the close callback, just before
                            // closedAt. Allow timestamp tolerance around its second tick.
                            guard let updated = self.monitor.lastAppUpdate, updated.timeIntervalSince(closedAt) >= 9 else {
                                fputs("Process monitoring stopped while the panel was closed.\n", stderr)
                                exit(1)
                            }
                            record("idle-after-second-panel")
                            do {
                                let data = try JSONSerialization.data(withJSONObject: samples, options: [.prettyPrinted, .sortedKeys])
                                print(String(decoding: data, as: UTF8.self))
                            } catch { exit(1) }
                            NSApp.terminate(nil)
                        }
                    }
                }
            }
        }
    }
}

MainActor.assumeIsolated {
if let index = CommandLine.arguments.firstIndex(of: "--inspect-process") {
    guard CommandLine.arguments.indices.contains(index + 1),
          let pid = Int32(CommandLine.arguments[index + 1]), pid > 1,
          let sample = ProcessSample.readAll()?.first(where: { $0.pid == pid }) else {
        fputs("Usage: --inspect-process PID (a readable process owned by you).\n", stderr)
        exit(1)
    }
    do {
        let inspection = try ProcessInspection.read(sample)
        if CommandLine.arguments.contains("--json") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            print(String(decoding: try encoder.encode(inspection), as: UTF8.self))
        } else { print(inspection.displayText) }
    } catch { fputs("\(error.localizedDescription)\n", stderr); exit(1) }
} else if CommandLine.arguments.contains("--history-summary") || CommandLine.arguments.contains("--history-export") {
    runHistoryCommand()
} else if CommandLine.arguments.contains("--snapshot") {
    struct Diagnostic: Encodable {
        let memory: MemorySnapshot
        let memoryAccounting: SystemMemoryAccounting?
        let memoryProcessCoverage: MemoryProcessDiagnostic
        let apps: [AppDiagnostic]
        let readableProcesses: Int
        let sharedWebKitResidentBytes: UInt64
        let sharedWebKitProcessCount: Int
        let processes: [ProcessEntry]
        let highMemoryProcesses: [ProcessEntry]
        let highMemoryOrigins: [OriginDiagnostic]
    }
    struct MemoryProcessDiagnostic: Encodable {
        let listed: Int
        let readable: Int
        let unreadableOrExited: Int
        let residentFallbacks: Int
        let userFootprintBytes: UInt64
        let systemFootprintBytes: UInt64
        let systemProcesses: [ProcessSample]
    }
    struct OriginDiagnostic: Encodable {
        let pid: Int32
        let message: String
        let evidence: String
    }
    struct AppDiagnostic: Encodable {
        let name: String
        let pid: Int32
        let residentBytes: UInt64
        let processCount: Int
    }
    guard let memory = MemorySnapshot.read(), let reading = ProcessSample.readMemoryProcesses() else {
        fputs("Unable to read memory or processes.\n", stderr)
        exit(1)
    }
    let processes = reading.userSamples
    let groups = AppGrouping.group(apps: MemoryMonitor.runningApps(), processes: processes)
    let webKit = AppGrouping.unattributedWebKit(processes: processes, groups: groups)
    let highMemory = AgentActivityBridge.applying(
        to: BlenderActivityBridge.applying(to: ProcessInventory.highMemoryEntries(processes: processes)), samples: processes)
    let origins = ProcessOriginInspector.inspect(entries: highMemory, samples: processes)
    let diagnostic = Diagnostic(memory: memory, memoryAccounting: memory.accounting,
        memoryProcessCoverage: MemoryProcessDiagnostic(listed: reading.listedCount, readable: reading.samples.count,
            unreadableOrExited: reading.unreadableCount, residentFallbacks: reading.footprintFallbackCount,
            userFootprintBytes: reading.userSamples.reduce(0) { $0 + ($1.footprintBytes ?? $1.residentBytes) },
            systemFootprintBytes: reading.systemSamples.reduce(0) { $0 + ($1.footprintBytes ?? $1.residentBytes) },
            systemProcesses: reading.systemSamples), apps: groups.map {
        AppDiagnostic(name: $0.app.name, pid: $0.id, residentBytes: $0.residentBytes, processCount: $0.processCount)
    }, readableProcesses: processes.count,
       sharedWebKitResidentBytes: webKit.reduce(0) { $0 + $1.residentBytes }, sharedWebKitProcessCount: webKit.count,
       processes: AgentActivityBridge.applying(
           to: BlenderActivityBridge.applying(to: ProcessInventory.entries(processes: processes)), samples: processes),
       highMemoryProcesses: highMemory,
       highMemoryOrigins: highMemory.map { entry in
           let origin = origins[ProcessIdentity(entry.sample)] ?? .unavailable
           return OriginDiagnostic(pid: entry.id, message: origin.message, evidence: origin.evidence)
       })
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    encoder.dateEncodingStrategy = .iso8601
    do { print(String(decoding: try encoder.encode(diagnostic), as: UTF8.self)) }
    catch { fputs("Could not encode memory readings.\n", stderr); exit(1) }
} else {
    let application = NSApplication.shared
    let delegate = AppDelegate()
    application.delegate = delegate
    application.run()
}
}
