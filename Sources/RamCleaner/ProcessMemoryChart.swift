import AppKit
import RamCleanerCore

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
        }
        for (index, button) in legendButtons.enumerated() {
            button.isHidden = index >= latestSegments.count
            guard !button.isHidden else { continue }
            let segment = latestSegments[index]
            button.tag = index
            button.title = "\(shortName(for: segment)) (\(MemoryFormatting.bytes(segment.bytes))) ›"
            button.toolTip = summary(for: segment, sampleTime: bars.last?.sampleTime ?? now)
            button.setAccessibilityLabel("\(name(for: segment)), \(MemoryFormatting.bytes(segment.bytes)). Show processes.")
        }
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
            button.frame = NSRect(x: x + 11, y: y, width: max(1, bounds.width / 2 - 15), height: 16)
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

    @objc private func showLegendGroup(_ sender: NSButton) {
        guard latestSegments.indices.contains(sender.tag), let frame = bars.last else { return }
        showDetails(latestSegments[sender.tag], sampleTime: frame.sampleTime, anchor: sender.frame)
    }

    private func showDetails(_ segment: ProcessMemorySegment, sampleTime: TimeInterval, anchor: NSRect) {
        detailPopover?.close()
        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.contentViewController = MemoryGroupDetailController(segment: segment, names: history.names,
            title: shortName(for: segment), age: Int(max(0, now - sampleTime)))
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
        let title = NSTextField(labelWithString: groupTitle)
        title.font = .systemFont(ofSize: 14, weight: .semibold)
        title.lineBreakMode = .byTruncatingTail
        title.frame = NSRect(x: 14, y: height - 32, width: 422, height: 20)
        view.addSubview(title)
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
        let footnote = NSTextField(labelWithString: "Readable processes · footprint, or resident fallback · read-only breakdown")
        footnote.font = .systemFont(ofSize: 9)
        footnote.textColor = .secondaryLabelColor
        footnote.frame = NSRect(x: 14, y: 10, width: 422, height: 14)
        view.addSubview(footnote)
        table.reloadData()
    }

    func numberOfRows(in tableView: NSTableView) -> Int { members.count }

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
