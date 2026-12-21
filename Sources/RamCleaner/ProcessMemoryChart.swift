import AppKit
import RamCleanerCore

/// The macOS-style warning shown before any force quit.
@MainActor
func confirmForceQuitAlert(_ name: String) -> Bool {
    let alert = NSAlert()
    alert.messageText = "Force quit \(name)?"
    alert.informativeText = "You will lose any unsaved changes in \(name)."
    alert.alertStyle = .warning
    alert.addButton(withTitle: "Force Quit")
    alert.addButton(withTitle: "Cancel")
    return alert.runModal() == .alertFirstButtonReturn
}

/// A running app in a chart group; force is offered only after its normal Quit timed out.
struct AppQuitOption {
    let usage: AppUsage
    let blockedReason: String?
    var force = false
}

@MainActor
final class ProcessMemoryChart: NSView {
    static let preferredHeight: CGFloat = 264
    override var isFlipped: Bool { true }
    private var history = ProcessMemoryHistory()
    private var now: TimeInterval = 0
    private var bars: [ProcessMemoryBar] = []
    private var legendButtons: [NSButton] = []
    private var detailPopover: NSPopover?
    private var coverageText = ""
    /// Supplied by the owner: running apps in a group, each with the reason it cannot be quit now (or nil).
    var quitOptions: ((Set<ProcessMemoryIdentity>) -> [AppQuitOption])?
    /// The app and whether to force quit it (already confirmed by the user).
    var quitApp: ((AppUsage, Bool) -> Void)?
    var quitStatus: (() -> String?)?
    /// Leftover Xcode helpers in a group, and the action that stops them.
    var xcodeHelpers: ((Set<ProcessMemoryIdentity>) -> [ProcessSample])?
    var stopXcodeHelpers: (([ProcessSample]) -> Void)?
    /// Replaceable so self-tests never show a modal alert.
    var confirmForceQuit: (String) -> Bool = confirmForceQuitAlert
    /// The one action each legend entry's close icon performs, if any.
    private enum LegendAction { case quit(AppQuitOption), stopHelpers([ProcessSample]) }
    private var legendActions: [LegendAction?] = []
    private var legendCloseButtons: [NSButton] = []
    private var plot: NSRect {
        NSRect(x: 42, y: 28, width: max(1, bounds.width - 42), height: max(1, bounds.height - 134))
    }
    private var maximum: Double { max(1_048_576, bars.map(\.totalBytes).max() ?? 0) }
    private var latestSegments: [ProcessMemorySegment] { bars.last?.segments.filter { $0.bytes > 0 } ?? [] }

    func update(history: ProcessMemoryHistory, now: TimeInterval, reading: ProcessMemoryReading? = nil) {
        self.history = history
        self.now = now
        bars = history.bars(now: now)
        if let reading {
            coverageText = "\(reading.samples.count) readable / \(reading.listedCount) listed · \(reading.unreadableCount) unreadable or exited · \(reading.footprintFallbackCount) resident fallbacks"
        } else {
            coverageText = "Process inventory unavailable; showing the last measurement"
        }
        while legendButtons.count < latestSegments.count {
            let button = MemoryLegendButton(title: "", target: self, action: #selector(showLegendGroup(_:)))
            button.bezelStyle = .inline
            button.isBordered = false
            button.alignment = .left
            button.font = .systemFont(ofSize: 9)
            button.lineBreakMode = .byTruncatingTail
            button.setAccessibilityHelp("Open the process memory breakdown for this group.")
            addSubview(button)
            legendButtons.append(button)
            let close = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill", accessibilityDescription: "Quit")!,
                                 target: self, action: #selector(performLegendAction(_:)))
            close.isBordered = false
            close.imageScaling = .scaleProportionallyDown
            close.isHidden = true
            addSubview(close)
            legendCloseButtons.append(close)
        }
        legendActions = latestSegments.map(legendAction(for:))
        for (index, button) in legendButtons.enumerated() {
            button.isHidden = index >= latestSegments.count
            guard !button.isHidden else { continue }
            let segment = latestSegments[index]
            button.tag = index
            button.title = "\(shortName(for: segment)) (\(MemoryFormatting.bytes(segment.bytes))) ›"
            button.toolTip = summary(for: segment, sampleTime: bars.last?.sampleTime ?? now)
            button.setAccessibilityLabel("\(name(for: segment)), \(MemoryFormatting.bytes(segment.bytes)). Show processes.")
        }
        for (index, close) in legendCloseButtons.enumerated() {
            close.tag = index
            let action = legendActions.indices.contains(index) ? legendActions[index] : nil
            close.isHidden = action == nil
            switch action {
            case .quit(let option)?:
                let name = option.usage.app.name
                close.contentTintColor = option.force ? .systemRed : .tertiaryLabelColor
                close.toolTip = option.force
                    ? "Force quit \(name). It did not quit within 20 seconds; unsaved changes are lost."
                    : "Quit \(name) like Command-Q. It can still ask to save changes."
                close.setAccessibilityLabel((option.force ? "Force quit " : "Quit ") + name)
            case .stopHelpers(let helpers)?:
                close.contentTintColor = .tertiaryLabelColor
                close.toolTip = "Stop leftover Xcode helpers: " +
                    helpers.map { URL(fileURLWithPath: $0.path).lastPathComponent }.joined(separator: ", ") +
                    ". Xcode starts them again when needed."
                close.setAccessibilityLabel("Stop Xcode helpers")
            case nil: break
            }
        }
        (detailPopover?.contentViewController as? MemoryGroupDetailController)?.refreshQuitStatus()
        needsLayout = true
        needsDisplay = true
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
        setAccessibilityLabel("Readable app and system process footprints over the last 120 seconds. \(coverageText). Process footprints differ from total physical RAM. Click a segment or a legend entry to inspect its processes. Gaps use the last measurement.")
    }

    override func layout() {
        super.layout()
        removeAllToolTips()
        addToolTip(plot, owner: self, userData: nil)
        for (index, button) in legendButtons.enumerated() {
            let x = CGFloat(index % 2) * bounds.width / 2
            let y = CGFloat(index / 2) * 16 + plot.maxY + 25
            let column = max(1, bounds.width / 2 - 15)
            guard legendCloseButtons.indices.contains(index), !legendCloseButtons[index].isHidden else {
                button.frame = NSRect(x: x + 11, y: y, width: column, height: 16)
                continue
            }
            // The close icon sits right after the name; the name truncates first when space is short.
            let text = (button.title as NSString).size(withAttributes: [.font: button.font ?? NSFont.systemFont(ofSize: 9)]).width + 6
            let width = min(text, column - 16)
            button.frame = NSRect(x: x + 11, y: y, width: width, height: 16)
            legendCloseButtons[index].frame = NSRect(x: button.frame.maxX + 1, y: y + 2, width: 12, height: 12)
        }
    }

    private func color(for segment: ProcessMemorySegment) -> NSColor {
        switch segment.kind {
        case .aiAgents: return .systemPurple
        case .youTubeMusic: return .systemRed
        case .vscode: return .systemBlue
        case .simulators: return .systemOrange
        case .developmentTools: return .systemGreen
        case .widgets: return .systemPink
        case .macOS: return .systemTeal
        case .systemServices: return .systemBrown
        case .sharedWebKit: return .systemIndigo
        case .other: return .systemGray
        case .app, .process, .developmentProject:
            // Swift's Hasher is randomly seeded; use a deterministic hash across launches.
            let hash = segment.kind.stackKey.utf8.reduce(UInt64(14695981039346656037)) { ($0 ^ UInt64($1)) &* 1099511628211 }
            return NSColor(calibratedHue: CGFloat(hash % 360) / 360, saturation: 0.62, brightness: 0.83, alpha: 1)
        }
    }

    private func bar(for frame: ProcessMemoryBar) -> NSRect {
        let age = floor(now) - floor(frame.time)
        let width = plot.width / CGFloat(ProcessMemoryHistory.duration)
        return NSRect(x: plot.minX + CGFloat(119 - age) * width, y: plot.minY,
                      width: max(0.5, width - 0.5), height: plot.height)
    }

    override func draw(_ dirtyRect: NSRect) {
        let total = bars.last.map { MemoryFormatting.bytes(UInt64($0.totalBytes)) } ?? "Unavailable"
        drawText("Apps & processes · \(total) · last 120 seconds", x: 0, y: 0, size: 11, weight: .medium)
        let peak = maximum
        for fraction in [0.0, 0.5, 1.0] {
            let y = plot.maxY - CGFloat(fraction) * plot.height
            NSColor.separatorColor.withAlphaComponent(0.4).setStroke()
            let grid = NSBezierPath()
            grid.move(to: NSPoint(x: plot.minX, y: y))
            grid.line(to: NSPoint(x: plot.maxX, y: y))
            grid.lineWidth = 0.5
            grid.stroke()
            drawText(MemoryFormatting.bytes(UInt64(peak * fraction)), x: 0, y: y - 6, size: 9)
        }
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(rect: plot).addClip()
        for frame in bars {
            let column = bar(for: frame)
            var y = plot.maxY
            for segment in frame.segments where segment.bytes > 0 {
                let height = CGFloat(Double(segment.bytes) / peak) * plot.height
                y -= height
                color(for: segment).setFill()
                NSRect(x: column.minX, y: y, width: column.width, height: height).fill()
            }
        }
        if let latest = bars.last { drawSegmentLabels(for: latest, peak: peak) }
        NSGraphicsContext.restoreGraphicsState()
        if bars.isEmpty {
            drawText("Collecting process history…", x: plot.minX + 30, y: plot.midY - 7, size: 11)
        }
        drawText("−120s", x: plot.minX, y: plot.maxY + 5, size: 9)
        drawText("−60s", x: plot.midX - 12, y: plot.maxY + 5, size: 9)
        drawText("Now", x: plot.maxX - 21, y: plot.maxY + 5, size: 9)
        for (index, segment) in latestSegments.enumerated() {
            let x = CGFloat(index % 2) * bounds.width / 2
            let y = CGFloat(index / 2) * 16 + plot.maxY + 25
            color(for: segment).setFill()
            NSBezierPath(roundedRect: NSRect(x: x, y: y + 5, width: 7, height: 7), xRadius: 2, yRadius: 2).fill()
        }
        drawText("App totals can differ from RAM used · click a group for details", x: 0, y: bounds.height - 13, size: 9)
    }

    private func drawSegmentLabels(for frame: ProcessMemoryBar, peak: Double) {
        let nameFont = NSFont.systemFont(ofSize: 9, weight: .medium)
        let memoryFont = NSFont.systemFont(ofSize: 9)
        let labelHeight: CGFloat = 16
        let padding: CGFloat = 5
        let gap: CGFloat = 8
        var y = plot.maxY
        for segment in frame.segments where segment.bytes > 0 {
            let height = CGFloat(Double(segment.bytes) / peak) * plot.height
            y -= height
            guard height >= labelHeight + 2 else { continue }
            let name = shortName(for: segment)
            let memory = MemoryFormatting.bytes(segment.bytes)
            let nameWidth = ceil((name as NSString).size(withAttributes: [.font: nameFont]).width)
            let memoryWidth = ceil((memory as NSString).size(withAttributes: [.font: memoryFont]).width)
            let width = min(plot.width - 8, nameWidth + gap + memoryWidth + padding * 2)
            let availableNameWidth = width - memoryWidth - gap - padding * 2
            guard availableNameWidth >= min(nameWidth, 24) else { continue }
            let badge = NSRect(x: plot.maxX - width - 4, y: y + (height - labelHeight) / 2,
                               width: width, height: labelHeight)
            NSColor.black.withAlphaComponent(0.72).setFill()
            NSBezierPath(roundedRect: badge, xRadius: 3, yRadius: 3).fill()
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineBreakMode = .byTruncatingTail
            (name as NSString).draw(in: NSRect(x: badge.minX + padding, y: badge.minY + 2,
                                              width: availableNameWidth, height: labelHeight - 4),
                                   withAttributes: [.font: nameFont, .foregroundColor: NSColor.white, .paragraphStyle: paragraph])
            (memory as NSString).draw(in: NSRect(x: badge.maxX - padding - memoryWidth, y: badge.minY + 2,
                                                width: memoryWidth, height: labelHeight - 4),
                                     withAttributes: [.font: memoryFont, .foregroundColor: NSColor.white])
        }
    }

    private func hit(at point: NSPoint) -> (ProcessMemoryBar, ProcessMemorySegment)? {
        guard plot.contains(point), let frame = bars.first(where: {
            let column = bar(for: $0)
            return point.x >= column.minX && point.x < column.maxX + 0.5
        }) else { return nil }
        let target = Double(plot.maxY - point.y) / Double(plot.height) * maximum
        var cumulative: Double = 0
        for segment in frame.segments {
            cumulative += Double(segment.bytes)
            if target >= cumulative - Double(segment.bytes), target < cumulative { return (frame, segment) }
        }
        return nil
    }

    @objc func view(_ view: NSView, stringForToolTip tag: NSView.ToolTipTag, point: NSPoint,
                    userData: UnsafeMutableRawPointer?) -> String {
        if let (frame, segment) = hit(at: point) { return summary(for: segment, sampleTime: frame.sampleTime) }
        return "Includes readable processes across all users, including root/system services. \(coverageText).\nProcess footprints differ from physical RAM; do not add them to wired/compressed RAM.\nClick a colored segment or a legend entry to see its processes."
    }

    override func mouseDown(with event: NSEvent) {
        let point = convert(event.locationInWindow, from: nil)
        guard let (frame, segment) = hit(at: point) else { super.mouseDown(with: event); return }
        showDetails(segment, sampleTime: frame.sampleTime, anchor: NSRect(x: point.x, y: point.y, width: 1, height: 1))
    }

    /// A close icon only when one click has one clear meaning: a single quittable app, or leftover helpers only.
    private func legendAction(for segment: ProcessMemorySegment) -> LegendAction? {
        let identities = Set(segment.members.map(\.identity))
        let apps = quitOptions?(identities) ?? []
        let helpers = xcodeHelpers?(identities) ?? []
        if apps.count == 1, helpers.isEmpty, let only = apps.first, only.blockedReason == nil { return .quit(only) }
        if apps.isEmpty, !helpers.isEmpty { return .stopHelpers(helpers) }
        return nil
    }

    @objc private func performLegendAction(_ sender: NSButton) {
        guard legendActions.indices.contains(sender.tag), let action = legendActions[sender.tag] else { return }
        switch action {
        case .quit(let option):
            guard !option.force || confirmForceQuit(option.usage.app.name) else { return }
            quitApp?(option.usage, option.force)
        case .stopHelpers(let helpers):
            stopXcodeHelpers?(helpers)
        }
        sender.isHidden = true
        needsLayout = true
    }

    @objc private func showLegendGroup(_ sender: NSButton) {
        guard latestSegments.indices.contains(sender.tag), let frame = bars.last else { return }
        let segment = latestSegments[sender.tag]
        // Clicking the open group's name again closes its breakdown.
        if let open = detailPopover, open.isShown,
           (open.contentViewController as? MemoryGroupDetailController)?.segmentKey == segmentKey(segment) {
            closeDetails()
            return
        }
        showDetails(segment, sampleTime: frame.sampleTime, anchor: sender.frame)
    }

    private func segmentKey(_ segment: ProcessMemorySegment) -> String { shortName(for: segment) }

    /// Closes the process breakdown, if one is open.
    func closeDetails() {
        detailPopover?.close()
        detailPopover = nil
    }

    private var popoverCloseObserver: NSObjectProtocol?

    override func viewWillMove(toWindow newWindow: NSWindow?) {
        super.viewWillMove(toWindow: newWindow)
        if newWindow == nil { closeDetails() }
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard popoverCloseObserver == nil else { return }
        // When the main panel closes, its breakdown closes with it.
        popoverCloseObserver = NotificationCenter.default.addObserver(
            forName: NSPopover.willCloseNotification, object: nil, queue: .main) { [weak self] note in
            MainActor.assumeIsolated {
                guard let self, let closing = note.object as? NSPopover, closing !== self.detailPopover,
                      closing.contentViewController?.view.window === self.window else { return }
                self.closeDetails()
            }
        }
    }

    private func showDetails(_ segment: ProcessMemorySegment, sampleTime: TimeInterval, anchor: NSRect) {
        detailPopover?.close()
        let popover = NSPopover()
        popover.behavior = .transient
        let detail = MemoryGroupDetailController(segment: segment, names: history.names,
            title: shortName(for: segment), age: Int(max(0, now - sampleTime)))
        detail.quitOptions = { [weak self] in self?.quitOptions?(Set(segment.members.map(\.identity))) ?? [] }
        detail.quitApp = { [weak self] in self?.quitApp?($0, $1) }
        detail.quitStatus = { [weak self] in self?.quitStatus?() }
        detail.xcodeHelpers = { [weak self] in self?.xcodeHelpers?(Set(segment.members.map(\.identity))) ?? [] }
        detail.stopXcodeHelpers = { [weak self] in self?.stopXcodeHelpers?($0) }
        detail.segmentKey = segmentKey(segment)
        detail.close = { [weak self] in self?.closeDetails() }
        popover.contentViewController = detail
        detailPopover = popover
        if window != nil { popover.show(relativeTo: anchor, of: self, preferredEdge: .maxX) }
    }

    /// Exercise real legend actions and historical segment hit testing without sending process signals.
    static func validateInteraction() -> Bool {
        let chart = ProcessMemoryChart(frame: NSRect(x: 0, y: 0, width: 532, height: preferredHeight))
        var history = ProcessMemoryHistory()
        let first = ProcessSample(pid: 10, parentPID: 1, residentBytes: 200 * 1_048_576,
                                  name: "codex", path: "/tools/codex", startSeconds: 100)
        let worker = ProcessSample(pid: 11, parentPID: 10, residentBytes: 20 * 1_048_576,
                                   name: "worker", path: "/tools/worker", startSeconds: 100)
        history.record(samples: [first, worker], now: 100)
        history.record(samples: [first], now: 101)
        chart.update(history: history, now: 101)
        chart.layoutSubtreeIfNeeded()
        guard let button = chart.legendButtons.first, chart.bounds.contains(button.frame) else { return false }
        button.performClick(nil)
        guard let latest = chart.detailPopover?.contentViewController as? MemoryGroupDetailController,
              latest.validatesRows(expected: [10]) else { return false }
        guard let bar = chart.bars.first else { return false }
        let point = NSPoint(x: chart.bar(for: bar).midX, y: chart.plot.maxY - chart.plot.height / 2)
        guard let (frame, segment) = chart.hit(at: point), frame.sampleTime == 100 else { return false }
        chart.showDetails(segment, sampleTime: frame.sampleTime, anchor: NSRect(origin: point, size: .zero))
        guard let earlier = chart.detailPopover?.contentViewController as? MemoryGroupDetailController,
              earlier.validatesRows(expected: [10, 11]) else { return false }
        // The breakdown's close button dismisses it.
        guard !earlier.closeButton.isHidden, earlier.view.bounds.contains(earlier.closeButton.frame) else { return false }
        earlier.closeButton.performClick(nil)
        guard chart.detailPopover == nil else { return false }
        let app = { (pid: Int32, name: String) -> AppUsage in
            let sample = ProcessSample(pid: pid, parentPID: 1, residentBytes: 1_048_576, name: name,
                                       path: "/Applications/\(name).app/Contents/MacOS/\(name)", startSeconds: 100)
            return AppGrouping.group(apps: [AppIdentity(pid: pid, name: name, bundlePath: "/Applications/\(name).app",
                                                        bundleIdentifier: nil)], processes: [sample])[0]
        }
        // Legend close icon: one quittable app quits directly; blocked apps get no icon.
        var legendQuits: [Int32] = []
        chart.quitOptions = { $0.contains(ProcessMemoryIdentity(first)) ? [AppQuitOption(usage: app(10, "Codex"), blockedReason: nil)] : [] }
        chart.quitApp = { usage, _ in legendQuits.append(usage.id) }
        chart.detailPopover = nil
        chart.update(history: history, now: 101)
        chart.layoutSubtreeIfNeeded()
        guard let close = chart.legendCloseButtons.first, !close.isHidden,
              close.frame.minX >= chart.legendButtons[0].frame.maxX, chart.bounds.contains(close.frame) else { return false }
        close.performClick(nil)
        guard legendQuits == [10], chart.detailPopover == nil else { return false }
        chart.quitOptions = { _ in [AppQuitOption(usage: app(10, "Codex"), blockedReason: "In use.")] }
        chart.update(history: history, now: 101)
        guard chart.legendCloseButtons[0].isHidden else { return false }
        chart.quitOptions = { _ in [AppQuitOption(usage: app(10, "Codex"), blockedReason: nil, force: true)] }
        chart.confirmForceQuit = { _ in false }
        chart.update(history: history, now: 101)
        chart.legendCloseButtons[0].performClick(nil)
        guard legendQuits == [10] else { return false }
        chart.quitOptions = nil
        chart.update(history: history, now: 101)
        guard chart.legendCloseButtons[0].isHidden else { return false }
        // Quit controls: one app gets a button, several get a menu, a blocked app is disabled. Nothing is quit.
        var quitRequests: [Int32] = []
        var forced: [Int32] = []
        chart.quitApp = { quitRequests.append($0.id); if $1 { forced.append($0.id) } }
        chart.quitStatus = { "Waiting" }
        chart.quitOptions = { $0.contains(ProcessMemoryIdentity(first)) ? [AppQuitOption(usage: app(10, "Codex"), blockedReason: nil)] : [] }
        button.performClick(nil)
        guard let single = chart.detailPopover?.contentViewController as? MemoryGroupDetailController,
              single.validatesQuitControl(title: "Quit Codex", items: nil, enabled: true) else { return false }
        single.quitButton.performClick(nil)
        guard quitRequests == [10], forced.isEmpty, single.footnote.stringValue == "Waiting" else { return false }
        // After a timed-out Quit: Force Quit, sent only when the confirmation is accepted.
        chart.quitOptions = { _ in [AppQuitOption(usage: app(10, "Codex"), blockedReason: nil, force: true)] }
        single.refreshQuitStatus()
        guard single.validatesQuitControl(title: "Force Quit Codex", items: nil, enabled: true) else { return false }
        var confirmations = 0
        single.confirmForceQuit = { _ in confirmations += 1; return false }
        single.quitButton.performClick(nil)
        guard confirmations == 1, forced.isEmpty else { return false }
        single.confirmForceQuit = { _ in true }
        single.quitButton.performClick(nil)
        guard forced == [10] else { return false }
        chart.quitOptions = { _ in [AppQuitOption(usage: app(10, "Codex"), blockedReason: nil, force: true),
                                    AppQuitOption(usage: app(12, "Xcode"), blockedReason: "Switch first.")] }
        button.performClick(nil)
        guard let multiple = chart.detailPopover?.contentViewController as? MemoryGroupDetailController,
              multiple.validatesQuitControl(title: nil, items: ["Force Quit Codex": true, "Xcode": false], enabled: true) else { return false }
        chart.quitOptions = { _ in [AppQuitOption(usage: app(12, "Xcode"), blockedReason: "Switch first.")] }
        button.performClick(nil)
        guard let blocked = chart.detailPopover?.contentViewController as? MemoryGroupDetailController,
              blocked.validatesQuitControl(title: "Quit Xcode", items: nil, enabled: false) else { return false }
        // No app but leftover helpers: a Stop button that sends exactly those helpers.
        chart.quitOptions = { _ in [] }
        var stoppedHelpers: [Int32] = []
        chart.xcodeHelpers = { $0.contains(ProcessMemoryIdentity(first)) ? [first] : [] }
        chart.stopXcodeHelpers = { stoppedHelpers += $0.map(\.pid) }
        button.performClick(nil)
        guard let helperDetail = chart.detailPopover?.contentViewController as? MemoryGroupDetailController,
              helperDetail.validatesQuitControl(title: "Stop Xcode helpers (200.0 MB)", items: nil, enabled: true) else { return false }
        helperDetail.quitButton.performClick(nil)
        guard stoppedHelpers == [10] else { return false }
        chart.quitOptions = { _ in [AppQuitOption(usage: app(12, "Xcode"), blockedReason: nil)] }
        button.performClick(nil)
        guard let mixed = chart.detailPopover?.contentViewController as? MemoryGroupDetailController,
              mixed.validatesQuitControl(title: nil, items: ["Xcode": true, "Stop Xcode helpers (200.0 MB)": true],
                                         enabled: true) else { return false }
        chart.quitOptions = { _ in [] }
        chart.xcodeHelpers = { _ in [] }
        button.performClick(nil)
        guard let none = chart.detailPopover?.contentViewController as? MemoryGroupDetailController,
              none.validatesQuitControl(title: nil, items: nil, enabled: false) else { return false }
        return true
    }

    private func summary(for segment: ProcessMemorySegment, sampleTime: TimeInterval) -> String {
        let leaders = segment.members.sorted {
            $0.bytes == $1.bytes ? $0.identity.pid < $1.identity.pid : $0.bytes > $1.bytes
        }.prefix(3).map {
            "\(history.names[$0.identity] ?? "Process") · PID \($0.identity.pid) · \(MemoryFormatting.bytes($0.bytes))"
        }
        return "\(name(for: segment)) · \(MemoryFormatting.bytes(segment.bytes))\n" +
            "Last measurement \(Int(max(0, now - sampleTime)))s ago\n" + leaders.joined(separator: "\n") +
            "\nPhysical footprint; resident memory when unavailable. Click to see all processes."
    }

    private func name(for segment: ProcessMemorySegment) -> String {
        "\(shortName(for: segment)) · \(segment.processCount) processes"
    }

    private func shortName(for segment: ProcessMemorySegment) -> String {
        if let identity = segment.identity { return history.names[identity] ?? "Process" }
        return segment.kind.title
    }

    private func drawText(_ text: String, x: CGFloat, y: CGFloat, size: CGFloat,
                          weight: NSFont.Weight = .regular) {
        (text as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [
            .font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: NSColor.secondaryLabelColor,
        ])
    }
}

/// Keep native keyboard/accessibility behavior with plain chart-label text instead of button shadows.
@MainActor
private final class MemoryLegendButton: NSButton {
    override func draw(_ dirtyRect: NSRect) {
        if isHighlighted {
            NSColor.controlAccentColor.withAlphaComponent(0.12).setFill()
            NSBezierPath(roundedRect: bounds, xRadius: 3, yRadius: 3).fill()
        }
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        (title as NSString).draw(in: bounds.insetBy(dx: 2, dy: 2), withAttributes: [
            .font: font ?? NSFont.systemFont(ofSize: 9),
            .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph,
        ])
        if window?.firstResponder === self {
            NSGraphicsContext.saveGraphicsState()
            NSFocusRingPlacement.only.set()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 1, dy: 1), xRadius: 3, yRadius: 3).fill()
            NSGraphicsContext.restoreGraphicsState()
        }
    }
}

@MainActor
private final class MemoryGroupDetailController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let segment: ProcessMemorySegment
    private let names: [ProcessMemoryIdentity: String]
    private let members: [ProcessMemoryUsage]
    private let groupTitle: String
    private let age: Int
    var quitOptions: (() -> [AppQuitOption])?
    var quitApp: ((AppUsage, Bool) -> Void)?
    var quitStatus: (() -> String?)?
    /// Asks before a force quit; replaceable so self-tests never show a modal alert.
    var confirmForceQuit: (String) -> Bool = confirmForceQuitAlert
    var xcodeHelpers: (() -> [ProcessSample])?
    var stopXcodeHelpers: (([ProcessSample]) -> Void)?
    var segmentKey = ""
    var close: (() -> Void)?
    fileprivate let closeButton = NSButton(image: NSImage(systemSymbolName: "xmark.circle.fill",
                                                          accessibilityDescription: "Close")!, target: nil, action: nil)
    private var options: [AppQuitOption] = []
    private var helpers: [ProcessSample] = []
    fileprivate let quitButton = NSButton(title: "", target: nil, action: nil)
    private let quitMenu = NSPopUpButton(frame: .zero, pullsDown: true)
    private let titleField = NSTextField(labelWithString: "")
    fileprivate let footnote = NSTextField(labelWithString: "Readable processes · footprint, or resident fallback")
    private var quitRequested = false

    init(segment: ProcessMemorySegment, names: [ProcessMemoryIdentity: String], title: String, age: Int) {
        self.segment = segment
        self.names = names
        self.members = segment.members.sorted {
            $0.bytes == $1.bytes ? $0.identity.pid < $1.identity.pid : $0.bytes > $1.bytes
        }
        self.groupTitle = title
        self.age = age
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UI") }

    override func loadView() {
        let height: CGFloat = min(360, 110 + CGFloat(members.count) * 24)
        view = NSView(frame: NSRect(x: 0, y: 0, width: 450, height: height))
        preferredContentSize = view.frame.size
        let title = titleField
        title.stringValue = groupTitle
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.frame = NSRect(x: 14, y: height - 32, width: 400, height: 20)
        view.addSubview(title)
        closeButton.isBordered = false
        closeButton.imageScaling = .scaleProportionallyUpOrDown
        closeButton.contentTintColor = .secondaryLabelColor
        closeButton.target = self
        closeButton.action = #selector(closeDetails)
        closeButton.toolTip = "Close (Esc)"
        closeButton.keyEquivalent = "\u{1b}"
        closeButton.frame = NSRect(x: 450 - 14 - 16, y: height - 30, width: 16, height: 16)
        view.addSubview(closeButton)
        for control in [quitButton, quitMenu] as [NSControl] {
            control.controlSize = .small
            control.font = .systemFont(ofSize: NSFont.smallSystemFontSize)
            control.target = self
            control.isHidden = true
            view.addSubview(control)
        }
        quitButton.bezelStyle = .rounded
        quitButton.action = #selector(quitSingleApp)
        quitMenu.autoenablesItems = false
        quitMenu.action = #selector(quitChosenApp(_:))
        configureQuitControl()
        let subtitle = NSTextField(labelWithString: "\(segment.processCount) processes · \(MemoryFormatting.bytes(segment.bytes)) · measured \(age)s ago")
        subtitle.font = .systemFont(ofSize: 10)
        subtitle.textColor = .secondaryLabelColor
        subtitle.frame = NSRect(x: 14, y: height - 51, width: 422, height: 16)
        view.addSubview(subtitle)
        let table = NSTableView()
        for (key, title, width) in [("name", "Process", 230.0), ("pid", "PID", 65.0), ("memory", "Memory", 100.0)] {
            let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(key))
            column.title = title
            column.width = width
            table.addTableColumn(column)
        }
        table.rowHeight = 24
        table.usesAlternatingRowBackgroundColors = true
        table.dataSource = self
        table.delegate = self
        let scroll = NSScrollView(frame: NSRect(x: 14, y: 32, width: 422, height: height - 90))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.documentView = table
        view.addSubview(scroll)
        footnote.lineBreakMode = .byTruncatingTail
        footnote.font = .systemFont(ofSize: 9)
        footnote.textColor = .secondaryLabelColor
        footnote.frame = NSRect(x: 14, y: 10, width: 422, height: 14)
        view.addSubview(footnote)
        table.reloadData()
    }

    /// One action gets a button ("Quit <name>" or "Stop Xcode helpers"); several share a "Quit app" menu.
    private func configureQuitControl() {
        options = quitOptions?() ?? []
        helpers = xcodeHelpers?() ?? []
        let actionCount = options.count + (helpers.isEmpty ? 0 : 1)
        quitButton.isHidden = actionCount != 1
        quitMenu.isHidden = actionCount < 2
        let control: NSControl
        if actionCount == 0 {
            titleField.frame.size.width = closeButton.frame.minX - 8 - titleField.frame.minX
            return
        } else if let only = options.first, actionCount == 1 {
            quitButton.title = (only.force ? "Force Quit " : "Quit ") + only.usage.app.name
            quitButton.isEnabled = only.blockedReason == nil
            quitButton.toolTip = only.blockedReason ?? (only.force
                ? "\(only.usage.app.name) did not quit within 20 seconds. Force quit it; unsaved changes are lost."
                : "Quit \(only.usage.app.name) like Command-Q. It can still ask to save changes. If it is still open after 20 seconds, Force Quit is offered.")
            control = quitButton
        } else if actionCount == 1 {
            quitButton.title = helperTitle
            quitButton.isEnabled = true
            quitButton.toolTip = helperToolTip
            control = quitButton
        } else {
            quitMenu.removeAllItems()
            quitMenu.addItem(withTitle: "Quit app")
            for (index, option) in options.enumerated() {
                let item = NSMenuItem(title: (option.force ? "Force Quit " : "") + option.usage.app.name,
                                      action: nil, keyEquivalent: "")
                item.tag = index
                item.isEnabled = option.blockedReason == nil
                item.toolTip = option.blockedReason
                quitMenu.menu?.addItem(item)
            }
            if !helpers.isEmpty {
                let item = NSMenuItem(title: helperTitle, action: nil, keyEquivalent: "")
                item.tag = Self.helperTag
                item.toolTip = helperToolTip
                quitMenu.menu?.addItem(item)
            }
            quitMenu.toolTip = "Quit one of these apps like Command-Q. Apps can still ask to save changes. An app still open after 20 seconds gets Force Quit."
            control = quitMenu
        }
        control.sizeToFit()
        let width = min(200, control.frame.width + 4)
        control.frame = NSRect(x: closeButton.frame.minX - 8 - width, y: view.bounds.height - 34, width: width, height: 24)
        titleField.frame.size.width = control.frame.minX - 8 - titleField.frame.minX
    }

    private static let helperTag = -2

    @objc private func closeDetails() { close?() }

    override func cancelOperation(_ sender: Any?) { close?() }

    private var helperTitle: String {
        let ids = Set(helpers.map(ProcessMemoryIdentity.init))
        let bytes = members.filter { ids.contains($0.identity) }.reduce(UInt64(0)) { $0 + $1.bytes }
        return "Stop Xcode helpers (\(MemoryFormatting.bytes(bytes)))"
    }

    private var helperToolTip: String {
        "Xcode is closed, but these helpers are still running: " +
            helpers.map { URL(fileURLWithPath: $0.path).lastPathComponent }.joined(separator: ", ") +
            ". Xcode starts them again when needed. Other processes in this group are left alone."
    }

    private func requestHelperStop() {
        guard !helpers.isEmpty else { return }
        quitRequested = true
        stopXcodeHelpers?(helpers)
        refreshQuitStatus()
    }

    func refreshQuitStatus() {
        guard isViewLoaded, quitRequested else { return }
        configureQuitControl()
        if let status = quitStatus?() {
            footnote.stringValue = status
            footnote.toolTip = status
        }
    }

    @objc private func quitSingleApp() {
        if options.isEmpty { requestHelperStop(); return }
        guard let only = options.first, options.count == 1 else { return }
        requestQuit(only)
    }

    @objc private func quitChosenApp(_ sender: NSPopUpButton) {
        guard let item = sender.selectedItem, sender.indexOfSelectedItem > 0 else { return }
        if item.tag == Self.helperTag { requestHelperStop(); return }
        guard options.indices.contains(item.tag) else { return }
        requestQuit(options[item.tag])
    }

    private func requestQuit(_ option: AppQuitOption) {
        guard !option.force || confirmForceQuit(option.usage.app.name) else { return }
        quitRequested = true
        quitApp?(option.usage, option.force)
        refreshQuitStatus()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { members.count }

    /// title: the single-app button, or nil; items: menu entries and whether each is enabled, or nil.
    func validatesQuitControl(title: String?, items: [String: Bool]?, enabled: Bool) -> Bool {
        _ = view
        if let title {
            guard !quitButton.isHidden, quitMenu.isHidden, quitButton.title == title,
                  quitButton.isEnabled == enabled, titleField.frame.maxX <= quitButton.frame.minX,
                  view.bounds.contains(quitButton.frame) else { return false }
        } else if items == nil {
            return quitButton.isHidden && quitMenu.isHidden
        }
        if let items {
            let actual = Dictionary(uniqueKeysWithValues: quitMenu.itemArray.dropFirst().map { ($0.title, $0.isEnabled) })
            guard quitButton.isHidden, !quitMenu.isHidden, actual == items,
                  view.bounds.contains(quitMenu.frame) else { return false }
        }
        return true
    }

    func validatesRows(expected: [Int32]) -> Bool {
        _ = view
        guard members.map({ $0.identity.pid }) == expected,
              let scroll = view.subviews.compactMap({ $0 as? NSScrollView }).first,
              let table = scroll.documentView as? NSTableView,
              table.numberOfRows == expected.count else { return false }
        return expected.indices.allSatisfy {
            (tableView(table, viewFor: table.tableColumns[1], row: $0) as? NSTextField)?.stringValue == String(expected[$0])
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard members.indices.contains(row), let key = tableColumn?.identifier.rawValue else { return nil }
        let member = members[row]
        let text: String
        switch key {
        case "pid": text = String(member.identity.pid)
        case "memory": text = MemoryFormatting.bytes(member.bytes)
        default: text = names[member.identity] ?? "Process"
        }
        let cell = NSTextField(labelWithString: text)
        cell.font = .systemFont(ofSize: 10)
        cell.lineBreakMode = .byTruncatingTail
        var context = member.kind.title
        if case .developmentProject(let path) = member.kind { context += " · Current project folder: " + path }
        cell.toolTip = "\(names[member.identity] ?? "Process") · \(context) · PID \(member.identity.pid) · \(MemoryFormatting.bytes(member.bytes))"
        return cell
    }
}
