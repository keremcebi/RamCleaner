import AppKit
import RamCleanerCore
import UniformTypeIdentifiers

extension MemoryPressure {
    var color: NSColor {
        switch self {
        case .normal: return .systemGreen
        case .warning: return .systemOrange
        case .critical: return .systemRed
        case .unknown: return .secondaryLabelColor
        }
    }
}

private class FlippedView: NSView {
    override var isFlipped: Bool { true }
    override func draw(_ dirtyRect: NSRect) {
        NSColor.windowBackgroundColor.setFill()
        bounds.fill()
    }
}

private func label(_ text: String, size: CGFloat = 12, weight: NSFont.Weight = .regular,
                   color: NSColor = .labelColor) -> NSTextField {
    let field = NSTextField(labelWithString: text)
    field.font = .systemFont(ofSize: size, weight: weight)
    field.textColor = color
    field.lineBreakMode = .byTruncatingTail
    return field
}

private enum PopoverLayout {
    static let width: CGFloat = 600
    static let contentWidth = width - 40
}

private func wrappedDetailHeight(_ text: String, width: CGFloat) -> CGFloat {
    let bounds = (text as NSString).boundingRect(
        with: NSSize(width: width, height: .greatestFiniteMagnitude),
        options: [.usesLineFragmentOrigin, .usesFontLeading],
        attributes: [.font: NSFont.systemFont(ofSize: 11)])
    return max(14, ceil(bounds.height))
}

/// A small native panel with one visible section and independently scrolling lists.
@MainActor
final class PopoverController: NSViewController, NSTableViewDataSource, NSTableViewDelegate {
    private let monitor: MemoryMonitor
    private let screen: NSScreen?
    private let content = FlippedView()
    private let headerHeight: CGFloat = 66
    private let tabsHeight: CGFloat = 44
    private let footerHeight: CGFloat = 40
    private enum Section: Int, CaseIterable {
        case memory, chats, cleanup
        var title: String {
            switch self {
            case .memory: return "Memory"
            case .chats: return "AI chats"
            case .cleanup: return "Cleanup"
            }
        }
        var previewName: String {
            switch self {
            case .memory: return "memory"
            case .chats: return "chats"
            case .cleanup: return "cleanup"
            }
        }
    }
    /// Cleanup lists what can be freed first, then large processes RamCleaner keeps, for context.
    private enum ProcessGroup { case actionable, large }
    private enum ProcessRow {
        case header(String)
        case entry(ProcessEntry, ProcessGroup)
        var entry: ProcessEntry? { if case let .entry(entry, _) = self { return entry }; return nil }
    }
    private let tabs = NSSegmentedControl()
    private var selectedSection: Section = .memory
    private let emptyState = label("", size: 12, color: .secondaryLabelColor)
    private let memoryCard = MemoryCardView(frame: NSRect(x: 20, y: 0, width: PopoverLayout.contentWidth,
                                                        height: ProcessMemoryChart.preferredHeight + 152))
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let processHeading = label("Cleanup", size: 13, weight: .semibold)
    private let agentHeading = label("AI chats", size: 13, weight: .semibold)
    private let agentTable = NSTableView()
    private let agentScroll = NSScrollView()
    private let agentStatus = label("", size: 10, color: .secondaryLabelColor)
    /// "Stop idle" progress and saved memory, beside the button.
    private let idleSavingsLabel = label("", size: 11, weight: .bold, color: .systemGreen)
    private var agentRows: [AgentChatRow] = []
    private var stoppingChats: Set<String> = []
    private var lastAgentStopResult: AgentChatStopper.Result?
    private let stopIdleChatsButton = NSButton(title: "Stop idle 5m+", target: nil, action: nil)
    private var idleChatStopTargets: [AgentChatRow] = []
    private var hostFootprintSamples: [String: [(uptime: TimeInterval, bytes: UInt64)]] = [:]
    private var lastRecordedHostSampleUptime: TimeInterval?
    private static let savingsAverageWindow: TimeInterval = 3
    private static let savedMessageDuration: TimeInterval = 30
    private static let idleChatStopMinimumSeconds: TimeInterval = 300
    private static let unknownChatManualStopQuietSeconds: TimeInterval = 120
    var agentStopDidSucceed: Bool? { lastAgentStopResult?.ok }
    private let refreshButton = NSButton()
    private let refreshSpinner = NSProgressIndicator()
    private let pageField = label("", size: 10, color: .secondaryLabelColor)
    private let previousPage = NSButton()
    private let nextPage = NSButton()
    private var pageIndex = 0
    private let pageSize = 10
    private var processRows: [ProcessRow] = []
    private var isTrackingAction = false
    private let actionStatus = NSTextField(wrappingLabelWithString: "")
    private let advisorBarHeight: CGFloat = 36
    private let advisorLabel = NSTextField(wrappingLabelWithString: "")
    private let advisorSpinner = NSProgressIndicator()
    private let applyPlanButton = NSButton(title: "Apply plan", target: nil, action: nil)
    private var advisorSuggestions: [ProcessIdentity: AdvisorSuggestion] = [:]
    private var advisorPlan: [AdvisorSuggestion] = []
    private var displayedOpportunities: [OptimizationOpportunity] {
        monitor.cleanupOpportunities
    }
    /// Everything with an action, ranked by Claude's verdict, then largest first. Each process appears once.
    private var displayedProcesses: [ProcessEntry] {
        var seen = Set<ProcessIdentity>()
        let all = monitor.manualSimulators.map(\.entry) + displayedOpportunities.map(\.entry) +
            monitor.manualGradleDaemons + monitor.manualEmulators + monitor.manualLocalhosts + monitor.manualDevelopmentTools
        return rankedByAdvice(all.filter { seen.insert(ProcessIdentity($0.sample)).inserted })
    }
    /// Processes over 500 MB that have no action, shown below the actionable ones, ranked the same way.
    private var largeProcesses: [ProcessEntry] {
        let actionable = Set(displayedProcesses.map { ProcessIdentity($0.sample) })
        return rankedByAdvice(monitor.highMemoryProcesses.filter { !actionable.contains(ProcessIdentity($0.sample)) })
    }
    /// Safe to stop, then restart, then your call, then no verdict, then keep.
    private func adviceRank(_ entry: ProcessEntry) -> Int {
        switch advisorSuggestions[ProcessIdentity(entry.sample)]?.verdict {
        case .stop?: return 0
        case .restart?: return 1
        case .askUser?: return 2
        case nil: return 3
        case .keep?: return 4
        }
    }
    private func rankedByAdvice(_ entries: [ProcessEntry]) -> [ProcessEntry] {
        entries.map { (entry: $0, rank: adviceRank($0), bytes: displayedBytes($0)) }.sorted {
            if $0.rank != $1.rank { return $0.rank < $1.rank }
            return $0.bytes != $1.bytes ? $0.bytes > $1.bytes : $0.entry.id < $1.entry.id
        }.map(\.entry)
    }
    private var orderedProcesses: [(entry: ProcessEntry, group: ProcessGroup)] {
        displayedProcesses.map { ($0, .actionable) } + largeProcesses.map { ($0, .large) }
    }
    private func displayedBytes(_ entry: ProcessEntry) -> UInt64 {
        monitor.simulator(for: entry)?.memoryBytes ?? entry.memoryBytes
    }

    init(monitor: MemoryMonitor, screen: NSScreen? = NSScreen.main) {
        self.monitor = monitor
        self.screen = screen
        super.init(nibName: nil, bundle: nil)
        preferredContentSize = NSSize(width: PopoverLayout.width, height: 323)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UI") }

    override func loadView() {
        view = FlippedView(frame: NSRect(origin: .zero, size: preferredContentSize))
        view.addSubview(content)
        tabs.segmentCount = Section.allCases.count
        tabs.trackingMode = .selectOne
        tabs.segmentStyle = .rounded
        tabs.segmentDistribution = .fill
        for section in Section.allCases { tabs.setLabel(section.title, forSegment: section.rawValue) }
        tabs.selectedSegment = selectedSection.rawValue
        tabs.target = self
        tabs.action = #selector(changeSection)
        tabs.setAccessibilityLabel("Sections")
        addHeader(tabs, NSRect(x: 20, y: headerHeight, width: PopoverLayout.contentWidth, height: 28))
        emptyState.alignment = .center
        content.addSubview(emptyState)
        addHeader(label("RamCleaner", size: 17, weight: .semibold), NSRect(x: 20, y: 19, width: PopoverLayout.width - 190, height: 23))
        refreshButton.image = NSImage(systemSymbolName: "arrow.clockwise", accessibilityDescription: "Refresh")
        refreshButton.isBordered = false
        refreshButton.toolTip = "Refresh memory and apps"
        refreshButton.target = self
        refreshButton.action = #selector(refresh)
        addHeader(refreshButton, NSRect(x: PopoverLayout.width - 90, y: 23, width: 28, height: 28))
        refreshSpinner.style = .spinning
        refreshSpinner.controlSize = .small
        refreshSpinner.isIndeterminate = true
        refreshSpinner.isDisplayedWhenStopped = false
        refreshSpinner.isHidden = true
        refreshSpinner.setAccessibilityLabel("Refreshing memory and apps")
        addHeader(refreshSpinner, NSRect(x: PopoverLayout.width - 84, y: 29, width: 16, height: 16))
        let settings = NSButton(image: NSImage(systemSymbolName: "gearshape", accessibilityDescription: "Settings")!,
                                target: self, action: #selector(showSettings(_:)))
        settings.isBordered = false
        addHeader(settings, NSRect(x: PopoverLayout.width - 50, y: 23, width: 28, height: 28))
        content.addSubview(memoryCard)
        memoryCard.processChart.quitOptions = { [weak self] identities in
            guard let monitor = self?.monitor else { return [] }
            return monitor.runningApps(among: identities).map {
                AppQuitOption(usage: $0, blockedReason: monitor.quitBlockReason(for: $0), force: monitor.canForceQuit($0))
            }
        }
        memoryCard.processChart.quitApp = { [weak self] usage, force in
            if force { self?.monitor.forceQuit(usage) } else { self?.monitor.quit(usage) }
        }
        memoryCard.processChart.quitStatus = { [weak self] in self?.monitor.actionMessage }
        memoryCard.processChart.xcodeHelpers = { [weak self] in self?.monitor.leftoverXcodeHelpers(among: $0) ?? [] }
        memoryCard.processChart.stopXcodeHelpers = { [weak self] in self?.monitor.stopXcodeHelpers($0) }
        content.addSubview(agentHeading)
        configureTable(agentTable, in: agentScroll)
        content.addSubview(agentScroll)
        content.addSubview(agentStatus)
        idleSavingsLabel.alignment = .right
        content.addSubview(idleSavingsLabel)
        stopIdleChatsButton.bezelStyle = .rounded
        stopIdleChatsButton.controlSize = .small
        stopIdleChatsButton.target = self
        stopIdleChatsButton.action = #selector(stopIdleAgentChats)
        content.addSubview(stopIdleChatsButton)
        add(processHeading, NSRect(x: 20, y: 253, width: PopoverLayout.contentWidth, height: 26))

        configureTable(table, in: scroll)
        content.addSubview(scroll)
        previousPage.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Previous processes")
        previousPage.isBordered = false
        previousPage.target = self
        previousPage.action = #selector(showPreviousPage)
        add(previousPage, NSRect(x: 20, y: 473, width: 26, height: 22))
        nextPage.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Next processes")
        nextPage.isBordered = false
        nextPage.target = self
        nextPage.action = #selector(showNextPage)
        add(nextPage, NSRect(x: PopoverLayout.width - 46, y: 473, width: 26, height: 22))
        pageField.alignment = .center
        add(pageField, NSRect(x: 70, y: 478, width: PopoverLayout.width - 140, height: 16))
        advisorLabel.font = .systemFont(ofSize: 11)
        advisorLabel.maximumNumberOfLines = 2
        advisorLabel.lineBreakMode = .byTruncatingTail
        advisorLabel.isSelectable = true
        content.addSubview(advisorLabel)
        advisorSpinner.style = .spinning
        advisorSpinner.controlSize = .small
        advisorSpinner.isIndeterminate = true
        advisorSpinner.isDisplayedWhenStopped = false
        advisorSpinner.setAccessibilityLabel("Claude is analyzing")
        content.addSubview(advisorSpinner)
        applyPlanButton.bezelStyle = .rounded
        applyPlanButton.controlSize = .small
        applyPlanButton.target = self
        applyPlanButton.action = #selector(applyAdvisorPlan)
        content.addSubview(applyPlanButton)
        actionStatus.font = .systemFont(ofSize: 11)
        actionStatus.textColor = .secondaryLabelColor
        actionStatus.maximumNumberOfLines = 2
        actionStatus.isSelectable = true
        view.addSubview(actionStatus)

        update()
    }

    private func configureTable(_ table: NSTableView, in scroll: NSScrollView) {
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("app"))
        column.width = PopoverLayout.contentWidth - 5
        table.addTableColumn(column)
        table.headerView = nil
        // Rows provide their own spacing; automatic AppKit insets can clip a single activity row.
        table.style = .plain
        table.rowHeight = AppRowView.singleRowHeight
        table.intercellSpacing = .zero
        table.columnAutoresizingStyle = .uniformColumnAutoresizingStyle
        table.backgroundColor = .clear
        table.selectionHighlightStyle = .none
        table.dataSource = self
        table.delegate = self
        scroll.documentView = table
    }

    private func add(_ subview: NSView, _ frame: NSRect) {
        subview.frame = frame
        content.addSubview(subview)
    }

    private func addHeader(_ subview: NSView, _ frame: NSRect) {
        subview.frame = frame
        view.addSubview(subview)
    }

    override func viewDidAppear() {
        super.viewDidAppear()
        layoutContent()
    }

    func update() {
        guard isViewLoaded, !isTrackingAction else { return }
        memoryCard.snapshot = monitor.snapshot
        memoryCard.processReading = monitor.memoryProcessReading
        memoryCard.processChart.update(history: monitor.processMemoryHistory,
                                       now: ProcessInfo.processInfo.systemUptime, reading: monitor.memoryProcessReading)
        memoryCard.needsDisplay = true
        actionStatus.stringValue = monitor.actionMessage ?? monitor.error ?? ""
        actionStatus.toolTip = actionStatus.stringValue
        refreshButton.isEnabled = !monitor.isUserRefreshing
        refreshButton.isHidden = monitor.isUserRefreshing
        refreshSpinner.isHidden = !monitor.isUserRefreshing
        if monitor.isUserRefreshing {
            refreshSpinner.startAnimation(nil)
        } else {
            refreshSpinner.stopAnimation(nil)
        }
        updateAdvisor()
        rebuildProcessRows()
        updateAgentChats()
        agentTable.reloadData()
        table.reloadData()
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<processRows.count))
        layoutContent()
    }

    private func totalBytes(_ entries: [ProcessEntry]) -> UInt64 {
        entries.reduce(UInt64(0)) { total, entry in
            let (sum, overflow) = total.addingReportingOverflow(displayedBytes(entry))
            return overflow ? .max : sum
        }
    }

    private func groupTitle(_ group: ProcessGroup, actionable: [ProcessEntry], large: [ProcessEntry]) -> String {
        switch group {
        case .actionable: return "Can free (\(actionable.count) · \(MemoryFormatting.bytes(totalBytes(actionable))))"
        case .large: return "Other processes over 500 MB (\(large.count) · \(MemoryFormatting.bytes(totalBytes(large))))"
        }
    }

    /// Pages count processes only; a group heading starts each group on every page it appears on.
    private func rebuildProcessRows() {
        processRows.removeAll(keepingCapacity: true)
        let actionable = displayedProcesses
        let large = largeProcesses
        let ordered = actionable.map { ($0, ProcessGroup.actionable) } + large.map { ($0, ProcessGroup.large) }
        pageIndex = min(pageIndex, max(0, (ordered.count - 1) / pageSize))
        let start = min(pageIndex * pageSize, ordered.count)
        let end = min(start + pageSize, ordered.count)
        previousPage.isEnabled = pageIndex > 0
        nextPage.isEnabled = end < ordered.count
        pageField.stringValue = ordered.isEmpty ? "" : "\(start + 1)–\(end) of \(ordered.count) processes"
        var group: ProcessGroup?
        for (entry, entryGroup) in ordered[start..<end] {
            if entryGroup != group {
                processRows.append(.header(groupTitle(entryGroup, actionable: actionable, large: large)))
                group = entryGroup
            }
            processRows.append(.entry(entry, entryGroup))
        }
    }

    private func pageAndRow(ofPID pid: Int32) -> (page: Int, entry: ProcessEntry)? {
        guard let index = orderedProcesses.firstIndex(where: { $0.entry.id == pid }) else { return nil }
        return (index / pageSize, orderedProcesses[index].entry)
    }

    private func tableRow(ofPID pid: Int32) -> Int? {
        processRows.firstIndex { $0.entry?.id == pid }
    }

    @objc private func changeSection() {
        guard let section = Section(rawValue: tabs.selectedSegment) else { return }
        selectedSection = section
        layoutContent()
    }

    /// Select a section for diagnostic previews, using the same control as a click.
    @discardableResult
    func selectTab(named name: String) -> Bool {
        _ = view
        guard let section = Section.allCases.first(where: { $0.previewName == name }) else { return false }
        tabs.selectedSegment = section.rawValue
        tabs.performClick(nil)
        return selectedSection == section
    }

    private func layoutContent(heightLimit: CGFloat? = nil) {
        let size = NSSize(width: PopoverLayout.width, height: min(550, heightLimit ?? maximumPopoverHeight))
        if preferredContentSize != size {
            preferredContentSize = size
            view.setFrameSize(size)
        }
        tabs.selectedSegment = selectedSection.rawValue
        let bodyHeight = max(0, size.height - headerHeight - tabsHeight - footerHeight)
        content.frame = NSRect(x: 0, y: headerHeight + tabsHeight, width: size.width, height: bodyHeight)
        actionStatus.isHidden = actionStatus.stringValue.isEmpty
        actionStatus.frame = NSRect(x: 20, y: content.frame.maxY + 8,
                                    width: PopoverLayout.contentWidth, height: 28)
        // Each section has its own scroll view; the panel itself never scrolls.
        for subview in content.subviews { subview.isHidden = true }
        emptyState.frame = NSRect(x: 20, y: 48, width: PopoverLayout.contentWidth, height: 20)
        switch selectedSection {
        case .memory:
            memoryCard.isHidden = false
            memoryCard.frame = NSRect(x: 20, y: 0, width: PopoverLayout.contentWidth, height: bodyHeight)
            memoryCard.needsLayout = true
        case .chats:
            agentHeading.isHidden = false
            let stopIdleWidth = max(120, ceil(stopIdleChatsButton.fittingSize.width))
            idleSavingsLabel.isHidden = idleSavingsLabel.stringValue.isEmpty
            let savingsWidth = idleSavingsLabel.isHidden ? 0 : min(300, ceil(idleSavingsLabel.fittingSize.width) + 2)
            let savingsGap: CGFloat = idleSavingsLabel.isHidden ? 0 : 8
            agentHeading.frame = NSRect(x: 20, y: 0, width: PopoverLayout.contentWidth - stopIdleWidth - 12 - savingsWidth - savingsGap,
                                        height: 26)
            idleSavingsLabel.frame = NSRect(x: 16 + PopoverLayout.contentWidth - stopIdleWidth - 8 - savingsWidth, y: 5,
                                            width: savingsWidth, height: 16)
            stopIdleChatsButton.isHidden = agentRows.isEmpty
            stopIdleChatsButton.frame = NSRect(x: 16 + PopoverLayout.contentWidth - stopIdleWidth, y: 1,
                                               width: stopIdleWidth, height: 24)
            agentStatus.isHidden = agentStatus.stringValue.isEmpty
            let statusHeight: CGFloat = agentStatus.isHidden ? 0 : 24
            agentStatus.frame = NSRect(x: 20, y: bodyHeight - 20, width: PopoverLayout.contentWidth, height: 16)
            agentScroll.isHidden = agentRows.isEmpty
            agentScroll.frame = NSRect(x: 20, y: 30, width: PopoverLayout.contentWidth,
                                      height: max(0, bodyHeight - 30 - statusHeight))
            if agentRows.isEmpty { showEmptyState("No AI chats detected") }
        case .cleanup:
            processHeading.isHidden = false
            processHeading.frame = NSRect(x: 20, y: 0, width: PopoverLayout.contentWidth, height: 26)
            let listY = layoutAdvisorBar()
            scroll.isHidden = processRows.isEmpty
            scroll.frame = NSRect(x: 20, y: listY, width: PopoverLayout.contentWidth,
                                  height: max(0, bodyHeight - listY - 30))
            if processRows.isEmpty {
                showEmptyState("Nothing to free, and no process is using over 500 MB")
            } else {
                layoutPaging(previous: previousPage, next: nextPage, field: pageField, y: bodyHeight - 24)
            }
        }
    }

    private func updateAdvisor() {
        let resolution = monitor.advisorResolution()
        // A verdict on an item Claude could not act on is always "keep": hide it rather than present it as advice.
        advisorSuggestions = Dictionary((resolution?.suggestions ?? []).filter(\.hadChoice).map { ($0.target.rootIdentity, $0) },
                                        uniquingKeysWith: { first, _ in first })
        advisorPlan = resolution?.plan ?? []
        advisorLabel.textColor = .secondaryLabelColor
        applyPlanButton.isHidden = true
        switch monitor.advisor.status {
        case .needsKey:
            advisorLabel.stringValue = "Add a Claude API key in Settings › Claude analysis… to get an explanation and verdict for each process."
        case .off, .idle:
            advisorLabel.stringValue = ""
        case .analyzing:
            advisorLabel.stringValue = resolution == nil ? "Claude is analyzing your processes…" : "Claude is updating its analysis…"
        case .ready:
            advisorLabel.stringValue = ""
        case .failed(let message):
            advisorLabel.stringValue = "Claude analysis failed. \(message)"
            advisorLabel.textColor = .systemRed
        }
        advisorLabel.toolTip = advisorLabel.stringValue
        if !advisorPlan.isEmpty {
            let bytes = advisorPlan.reduce(UInt64(0)) { $0 + $1.memoryBytes }
            applyPlanButton.title = "Apply plan (\(advisorPlan.count) · \(MemoryFormatting.bytes(bytes)))"
            applyPlanButton.toolTip = "Stop the items Claude is confident about. RamCleaner checks each one again first."
            applyPlanButton.isHidden = false
        }
        if monitor.advisor.status == .analyzing { advisorSpinner.startAnimation(nil) } else { advisorSpinner.stopAnimation(nil) }
    }

    /// Places the Claude bar under the section heading and returns where the list starts.
    private func layoutAdvisorBar() -> CGFloat {
        let visible = !advisorLabel.stringValue.isEmpty || monitor.advisor.status == .analyzing || !advisorPlan.isEmpty
        advisorLabel.isHidden = !visible
        advisorSpinner.isHidden = !visible || monitor.advisor.status != .analyzing
        applyPlanButton.isHidden = !visible || advisorPlan.isEmpty
        guard visible else { return 30 }
        let buttonWidth: CGFloat = applyPlanButton.isHidden ? 0 : 190
        let spinnerWidth: CGFloat = advisorSpinner.isHidden ? 0 : 22
        advisorSpinner.frame = NSRect(x: 20, y: 30 + (advisorBarHeight - 16) / 2, width: 16, height: 16)
        let labelWidth = PopoverLayout.contentWidth - spinnerWidth - buttonWidth - (buttonWidth > 0 ? 8 : 0)
        let labelHeight = min(advisorBarHeight, wrappedDetailHeight(advisorLabel.stringValue, width: labelWidth - 4) + 4)
        advisorLabel.frame = NSRect(x: 20 + spinnerWidth, y: 30 + (advisorBarHeight - labelHeight) / 2,
                                    width: labelWidth, height: labelHeight)
        applyPlanButton.frame = NSRect(x: 20 + PopoverLayout.contentWidth - buttonWidth, y: 30 + (advisorBarHeight - 24) / 2,
                                       width: buttonWidth, height: 24)
        return 30 + advisorBarHeight + 4
    }

    private func advice(for identity: ProcessIdentity) -> (text: String, color: NSColor)? {
        guard let suggestion = advisorSuggestions[identity] else { return nil }
        var text = "Claude · \(suggestion.verdict.label)"
        if !suggestion.explanation.isEmpty { text += ": \(suggestion.explanation)" }
        if let reason = suggestion.disabledReason { text += " (\(reason))" }
        let color: NSColor
        switch suggestion.verdict {
        case .stop, .restart: color = .systemGreen
        case .askUser: color = .systemOrange
        case .keep: color = .secondaryLabelColor
        }
        return (text, color)
    }

    private func adviceHeight(for identity: ProcessIdentity) -> CGFloat {
        guard let advice = advice(for: identity) else { return 0 }
        // Text fields need a few points beyond the measured text, or the last wrapped line is clipped.
        return wrappedDetailHeight(advice.text, width: PopoverLayout.contentWidth - 24) + 6
    }

    private func applyAdvice(to cell: AppRowView, identity: ProcessIdentity) {
        if let advice = advice(for: identity) {
            cell.adviceField.stringValue = advice.text
            cell.adviceField.textColor = advice.color
            cell.adviceField.toolTip = advice.text
            cell.adviceField.isHidden = false
            cell.adviceHeight = adviceHeight(for: identity) - 2
        } else {
            cell.adviceField.stringValue = ""
            cell.adviceField.isHidden = true
            cell.adviceHeight = 0
        }
    }

    private func advisorName(_ suggestion: AdvisorSuggestion) -> String {
        switch suggestion.target {
        case .simulator(let deviceID, _):
            return monitor.manualSimulators.first { $0.id == deviceID }.map { "iOS Simulator · \($0.name)" } ?? "iOS Simulator"
        case .process(let identity):
            return monitor.advisorEntry(identity).map { "\($0.category.rawValue) · \($0.title)" } ?? "Process"
        case .agentChat:
            return "AI chat"
        }
    }

    @objc private func applyAdvisorPlan() {
        let plan = monitor.advisorResolution()?.plan ?? []
        guard !plan.isEmpty else { update(); return }
        let bytes = plan.reduce(UInt64(0)) { $0 + $1.memoryBytes }
        let alert = NSAlert()
        alert.messageText = "Stop \(plan.count) item\(plan.count == 1 ? "" : "s") to free about \(MemoryFormatting.bytes(bytes))?"
        alert.informativeText = plan.map {
            "• \(advisorName($0)) (\(MemoryFormatting.bytes($0.memoryBytes)))" + ($0.explanation.isEmpty ? "" : ": \($0.explanation)")
        }.joined(separator: "\n") + "\n\nEach item uses its own Stop or Quit action, and RamCleaner checks it again first. Ongoing work in these items will end."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Stop \(plan.count)")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        // Re-resolve after the modal: anything that changed while it was open is skipped.
        let current = monitor.advisorResolution()?.plan ?? []
        let applied = current.filter { suggestion in
            plan.contains { $0.ref == suggestion.ref } && monitor.performAdvisorAction(suggestion)
        }.count
        monitor.actionMessage = applied == plan.count
            ? "Applied Claude's plan: stopping \(applied) item\(applied == 1 ? "" : "s")."
            : "Applied \(applied) of \(plan.count) suggestions; the rest changed since the analysis."
        update()
    }

    private func showEmptyState(_ message: String) {
        emptyState.stringValue = message
        emptyState.isHidden = false
    }

    private func layoutPaging(previous: NSButton, next: NSButton, field: NSTextField, y: CGFloat) {
        previous.isHidden = !previous.isEnabled && !next.isEnabled
        next.isHidden = previous.isHidden
        field.isHidden = false
        previous.frame.origin.y = y
        next.frame.origin.y = y
        field.frame.origin.y = y + 5
    }

    private var maximumPopoverHeight: CGFloat {
        // Leave room for the popover's border and arrow below the menu bar.
        let visibleHeight = (view.window?.screen ?? screen ?? NSScreen.main)?.visibleFrame.height ?? 800
        return max(headerHeight + tabsHeight + footerHeight + 138, visibleHeight - 40)
    }

    func selectAssistant(processID: Int32? = nil) {
        _ = view
        pageIndex = 0
        if let processID, let found = pageAndRow(ofPID: processID) { pageIndex = found.page }
        selectedSection = .cleanup
        update()
        if let processID, let row = tableRow(ofPID: processID) {
            table.scrollRowToVisible(row)
        }
    }

    /// Verify every tab, stable sizing, and usable lists on a small display.
    func validateLayout() -> Bool {
        _ = view
        let originalSection = selectedSection
        defer {
            selectedSection = originalSection
            update()
        }
        for section in Section.allCases {
            tabs.selectedSegment = section.rawValue
            tabs.performClick(nil)
            guard selectedSection == section else { return false }
            let normalSize = preferredContentSize
            update()
            guard selectedSection == section, tabs.selectedSegment == section.rawValue,
                  preferredContentSize == normalSize else { return false }
            if section == .memory {
                view.layoutSubtreeIfNeeded()
                guard memoryCard.validateDetails() else { return false }
            }
            layoutContent(heightLimit: 320)
            view.layoutSubtreeIfNeeded()
            guard preferredContentSize.height == 320, view.bounds.height == 320,
                  refreshButton.frame.maxY < tabs.frame.minY,
                  tabs.frame.maxY < content.frame.minY,
                  content.frame.maxY <= actionStatus.frame.minY,
                  actionStatus.frame.maxY <= view.bounds.maxY,
                  content.subviews.filter({ !$0.isHidden }).allSatisfy({ content.bounds.contains($0.frame) }),
                  memoryCard.isHidden == (section != .memory),
                  agentHeading.isHidden == (section != .chats),
                  processHeading.isHidden == (section != .cleanup) else { return false }
            let activeScroll: NSScrollView?
            switch section {
            case .memory: activeScroll = nil
            case .chats: activeScroll = agentRows.isEmpty ? nil : agentScroll
            case .cleanup: activeScroll = processRows.isEmpty ? nil : scroll
            }
            if let activeScroll, let document = activeScroll.documentView {
                let originalOrigin = activeScroll.contentView.bounds.origin
                document.scrollToVisible(NSRect(x: 0, y: max(0, document.bounds.height - 1), width: 1, height: 1))
                guard activeScroll.documentVisibleRect.maxY >= document.bounds.maxY - 1 else { return false }
                activeScroll.contentView.scroll(to: originalOrigin)
                activeScroll.reflectScrolledClipView(activeScroll.contentView)
            }
        }
        return true
    }

    func prepareForClose() {
        refreshSpinner.stopAnimation(nil)
        for row in 0..<table.numberOfRows {
            (table.view(atColumn: 0, row: row, makeIfNecessary: false) as? AppRowView)?.quitSpinner.stopAnimation(nil)
        }
    }

    /// Explicit diagnostic opt-in: exercise the same button action as a user click.
    /// Ordinary smoke tests use sendStop: false and never send a stop request.
    func exerciseDevelopmentStop(pid: Int32, sendStop: Bool = true) -> ProcessSample? {
        guard let found = pageAndRow(ofPID: pid),
              displayedProcesses.contains(where: { $0.id == pid }) else { return nil }
        let entry = found.entry
        guard entry.canManuallyStopGradle || entry.canManuallyStopEmulator || entry.canManuallyStopLocalhost ||
              monitor.canStopDevelopmentTool(entry) else { return nil }
        pageIndex = found.page
        selectedSection = .cleanup
        update()
        guard let row = tableRow(ofPID: pid),
              let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? AppRowView,
              !cell.quitButton.isHidden, cell.quitButton.isEnabled,
              cell.quitButton.acceptsFirstMouse(for: nil) else { return nil }
        // A refresh during mouse tracking must preserve the same actionable button.
        cell.quitButton.onTrackingChange?(true)
        update()
        guard table.view(atColumn: 0, row: row, makeIfNecessary: false) === cell else {
            cell.quitButton.onTrackingChange?(false)
            return nil
        }
        if sendStop { cell.quitButton.performClick(nil) }
        cell.quitButton.onTrackingChange?(false)
        return !sendStop || monitor.isQuitting(entry.sample) ? entry.sample : nil
    }

    /// Explicit diagnostic opt-in; ordinary smoke tests never stop a chat.
    func exerciseAgentStop(pid: Int32, chatID: String) -> Bool {
        selectedSection = .chats
        update()
        guard let row = agentRows.firstIndex(where: { $0.host.sample.pid == pid && $0.chat?.id == chatID }),
              let cell = agentTable.view(atColumn: 0, row: row, makeIfNecessary: true) as? AgentRowView,
              cell.stopButton.isEnabled, cell.stopButton.acceptsFirstMouse(for: nil) else { return false }
        let key = agentRows[row].key
        cell.stopButton.onTrackingChange?(true)
        update()
        guard agentTable.view(atColumn: 0, row: row, makeIfNecessary: false) === cell else {
            cell.stopButton.onTrackingChange?(false)
            return false
        }
        cell.stopButton.performClick(nil)
        cell.stopButton.onTrackingChange?(false)
        return stoppingChats.contains(key)
    }

    @objc private func showPreviousPage() {
        pageIndex = max(0, pageIndex - 1)
        update()
        if table.numberOfRows > 0 { table.scrollRowToVisible(0) }
    }

    @objc private func showNextPage() {
        guard nextPage.isEnabled else { return }
        pageIndex += 1
        update()
        if table.numberOfRows > 0 { table.scrollRowToVisible(0) }
    }

    /// Exercise grouped process paging and ranking during the CLI smoke check, without signaling a process.
    func validateNavigation() -> Bool {
        _ = view
        let originalPage = pageIndex
        let originalSection = selectedSection
        defer {
            pageIndex = originalPage
            selectedSection = originalSection
            update()
        }
        pageIndex = 0
        selectedSection = .cleanup
        update()
        let actionable = displayedProcesses
        // Actionable rows come first, by Claude's verdict then largest first; large rows have no action and are all over 500 MB.
        func inOrder(_ entries: [ProcessEntry]) -> Bool {
            zip(entries, entries.dropFirst()).allSatisfy { left, right in
                let l = adviceRank(left), r = adviceRank(right)
                return l != r ? l < r : displayedBytes(left) >= displayedBytes(right)
            }
        }
        guard inOrder(actionable), inOrder(largeProcesses),
              largeProcesses.allSatisfy({ $0.memoryBytes > ProcessInventory.highMemoryThresholdBytes }) else { return false }
        var ranked = orderedProcesses.map(\.entry.id)
        repeat {
            guard table.numberOfRows == processRows.count,
                  processRows.compactMap(\.entry).count <= pageSize,
                  !processHeading.isHidden,
                  scroll.isHidden == processRows.isEmpty else { return false }
            var previousGroup: ProcessGroup?
            for (row, item) in processRows.enumerated() {
                guard case let .entry(entry, group) = item else {
                    // A heading always starts a group.
                    guard processRows.indices.contains(row + 1),
                          case let .entry(_, next) = processRows[row + 1], next != previousGroup else { return false }
                    continue
                }
                if previousGroup != group {
                    guard row > 0, case .header = processRows[row - 1] else { return false }
                }
                guard ranked.first == entry.id,
                      let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? AppRowView else { return false }
                previousGroup = group
                if group == .large {
                    guard cell.quitButton.isHidden, !cell.originField.isHidden,
                          monitor.processOrigins[ProcessIdentity(entry.sample)] != nil else { return false }
                } else if let device = monitor.simulator(for: entry) {
                    guard cell.quitButton.title == "Shut down", !cell.quitButton.isHidden,
                          cell.quitButton.isEnabled, cell.quitButton.menu == nil,
                          cell.quitButton.simulator?.id == device.id,
                          cell.quitButton.acceptsFirstMouse(for: nil),
                          cell.memoryField.stringValue == MemoryFormatting.bytes(device.memoryBytes) else { return false }
                    cell.quitButton.onTrackingChange?(true)
                    update()
                    let sameCell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? AppRowView
                    cell.quitButton.onTrackingChange?(false)
                    guard sameCell === cell else { return false }
                } else if entry.developmentTool != nil, monitor.canStopDevelopmentTool(entry) {
                    guard cell.quitButton.title == "Restart", cell.quitButton.menu == nil,
                          !cell.originField.isHidden else { return false }
                }
                ranked.removeFirst()
            }
            guard nextPage.isEnabled else { break }
            let previousIndex = pageIndex
            showNextPage()
            guard pageIndex > previousIndex else { return false }
        } while true
        guard ranked.isEmpty else { return false }
        while previousPage.isEnabled {
            let previousIndex = pageIndex
            showPreviousPage()
            guard pageIndex < previousIndex else { return false }
        }
        return pageIndex == 0
    }

    func numberOfRows(in tableView: NSTableView) -> Int {
        tableView === agentTable ? agentRows.count : processRows.count
    }

    func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

    private func visibleIdleActivity(for entry: ProcessEntry) -> ProcessActivity? {
        let activity = monitor.assistant.activity[entry.id]
        guard let activity, activity.reliable, activity.idleSeconds > 30 else { return nil }
        return activity
    }

    private func updateAgentChats() {
        let now = ProcessInfo.processInfo.systemUptime
        let hosts = monitor.agentHosts
        let inactive = hosts.reduce(0) { $0 + $1.reviewableChats(now: now).count }
        let totalBytes = hosts.reduce(UInt64(0)) { total, host in
            let (sum, overflow) = total.addingReportingOverflow(host.footprintBytes)
            return overflow ? .max : sum
        }
        let heading = "AI chats (\(MemoryFormatting.bytes(totalBytes)))"
        agentHeading.stringValue = inactive > 0 ? "\(heading) · \(inactive) finished for 2+ min" : heading
        agentRows = hosts.flatMap { host in
            let chats = host.activity.chats.sorted {
                let left = ($0.idleSeconds(now: now) ?? 0) >= 120
                let right = ($1.idleSeconds(now: now) ?? 0) >= 120
                return left != right ? left : $0.id < $1.id
            }
            return chats.isEmpty ? [AgentChatRow(host: host, chat: nil)] : chats.map { AgentChatRow(host: host, chat: $0) }
        }
        let quiet = monitor.assistant.agentQuietActivity
        idleChatStopTargets = hosts.flatMap { host in
            (host.stoppableIdleChats(minimumIdleSeconds: Self.idleChatStopMinimumSeconds, now: now) +
             host.stoppableUnknownChats(processActivity: quiet, minimumQuietSeconds: Self.idleChatStopMinimumSeconds))
                .map { AgentChatRow(host: host, chat: $0) }
        }.filter { !stoppingChats.contains($0.key) && !monitor.autoStoppingChats.contains($0.key) }
        let count = idleChatStopTargets.count
        stopIdleChatsButton.title = count > 0 ? "Stop idle 5m+ (\(count))" : "Stop idle 5m+"
        stopIdleChatsButton.isEnabled = count > 0
        stopIdleChatsButton.toolTip = count > 0
            ? "Stop \(count) chat\(count == 1 ? "" : "s") finished and inactive for 5+ minutes, or with an unknown state and quiet for 5+ minutes."
            : "No stoppable chats have been finished and inactive, or quiet with an unknown state, for 5+ minutes."
        recordHostFootprints(hosts: hosts)
    }

    /// Keeps the last few seconds of each chat host's memory, one point per process scan.
    private func recordHostFootprints(hosts: [AgentHostSummary]) {
        guard let sampled = monitor.lastProcessSampleUptime, sampled != lastRecordedHostSampleUptime else { return }
        lastRecordedHostSampleUptime = sampled
        let live = Set(hosts.map(Self.hostKey))
        hostFootprintSamples = hostFootprintSamples.filter { live.contains($0.key) }
        for host in hosts {
            var samples = hostFootprintSamples[Self.hostKey(host), default: []]
            samples.append((uptime: sampled, bytes: host.footprintBytes))
            samples.removeAll { sampled - $0.uptime > Self.savingsAverageWindow }
            hostFootprintSamples[Self.hostKey(host)] = samples
        }
    }

    /// The host's average memory over the last 3 seconds of scans; its current value when no recent scan exists.
    private func recentAverageFootprint(of host: AgentHostSummary, now: TimeInterval) -> UInt64 {
        let recent = (hostFootprintSamples[Self.hostKey(host)] ?? []).filter { now - $0.uptime <= Self.savingsAverageWindow }
        guard !recent.isEmpty else { return host.footprintBytes }
        let total = recent.reduce(0.0) { $0 + Double($1.bytes) }
        return UInt64(total / Double(recent.count))
    }

    /// A chat with a known state follows the bridge; a Claude chat whose state is unknown needs quiet processes.
    private func canStop(_ row: AgentChatRow) -> Bool {
        guard let chat = row.chat else { return false }
        if row.host.activity.canStopUnknownClaudeChat(chat) {
            return (unknownChatQuietSeconds(row.host) ?? 0) >= Self.unknownChatManualStopQuietSeconds
        }
        return row.host.activity.canStop(chat)
    }

    private func unknownChatQuietSeconds(_ host: AgentHostSummary) -> TimeInterval? {
        host.quietSeconds(processActivity: monitor.assistant.agentQuietActivity)
    }

    private static func hostKey(_ host: AgentHostSummary) -> String { MemoryMonitor.agentHostKey(host) }

    @objc private func stopIdleAgentChats() {
        let targets = idleChatStopTargets
        guard !targets.isEmpty else { return }
        let rows = targets.filter { stoppingChats.insert($0.key).inserted }
        guard !rows.isEmpty else { return }
        lastAgentStopResult = nil
        // Freeze each host's 3-second average at the click, before stopping changes its memory.
        let now = ProcessInfo.processInfo.systemUptime
        var averages: [String: UInt64] = [:]
        rows.forEach { averages[Self.hostKey($0.host)] = recentAverageFootprint(of: $0.host, now: now) }
        // Remember each host's processes, so they can be measured again after the stop.
        var members: [String: Set<ProcessIdentity>] = [:]
        rows.forEach { members[Self.hostKey($0.host)] = monitor.hostMembers($0.host) }
        let expectedBytes = MemoryMonitor.saturatingSum(averages.values)
        idleSavingsLabel.stringValue = "Stopping \(rows.count) idle chat\(rows.count == 1 ? "" : "s")… Expected ~\(MemoryFormatting.bytes(expectedBytes))"
        idleSavingsLabel.toolTip = "Expected: the chats' average memory over the 3 seconds before the click. The memory actually freed is measured after they stop."
        agentStatus.stringValue = ""
        agentStatus.toolTip = nil
        update()
        // Stop different hosts at the same time; chats that share a host go one after another.
        let rowsByHost = Dictionary(grouping: rows, by: { Self.hostKey($0.host) }).values.map(Array.init)
        Task {
            let results = await withTaskGroup(of: [(row: AgentChatRow, result: AgentChatStopper.Result)].self) { group in
                for hostRows in rowsByHost {
                    group.addTask(priority: .userInitiated) {
                        hostRows.compactMap { row in row.chat.map { (row: row, result: AgentChatStopper.stop(host: row.host, chat: $0)) } }
                    }
                }
                var all: [(row: AgentChatRow, result: AgentChatStopper.Result)] = []
                for await hostResults in group { all += hostResults }
                return all
            }
            rows.forEach { stoppingChats.remove($0.key) }
            let stopped = results.filter(\.result.ok).count
            let failure = results.first { !$0.result.ok }?.result.message
            // Count each host once, even when several of its chats were stopped.
            let stoppedHosts = Set(results.filter(\.result.ok).map { Self.hostKey($0.row.host) })
            let before = averages.filter { stoppedHosts.contains($0.key) }
            let estimate = MemoryMonitor.saturatingSum(before.values)
            let stoppedText = stopped > 0
                ? (failure == nil ? "Stopped \(stopped) idle chat\(stopped == 1 ? "" : "s")" : "Stopped \(stopped) of \(rows.count) idle chats")
                : ""
            let error = failure.map { stopped > 0 ? $0 : "Stopped 0 of \(rows.count) idle chats. \($0)" } ?? ""
            let measuringText = stoppedText.isEmpty ? "" : stoppedText + " · Measuring…"
            idleSavingsLabel.stringValue = measuringText
            idleSavingsLabel.toolTip = stoppedText.isEmpty ? nil
                : "Expected ~\(MemoryFormatting.bytes(estimate)). Measuring what the stopped chats' processes use now."
            agentStatus.stringValue = error
            agentStatus.toolTip = error.isEmpty ? nil : error
            agentStatus.textColor = .systemRed
            update()
            lastAgentStopResult = AgentChatStopper.Result(ok: failure == nil, message: [stoppedText, error]
                .filter { !$0.isEmpty }.joined(separator: ". "))
            monitor.refresh()
            var savings = ""
            if !stoppedText.isEmpty {
                let freed = await monitor.measureFreedMemory(before: before, members: members.filter { stoppedHosts.contains($0.key) })
                savings = stoppedText + (freed.map { " · Freed \(MemoryFormatting.bytes($0))" }
                    ?? " · Freed ~\(MemoryFormatting.bytes(estimate)) (estimate)")
                // A newer stop may have taken the label meanwhile; leave it alone then.
                if idleSavingsLabel.stringValue == measuringText {
                    idleSavingsLabel.stringValue = savings
                    idleSavingsLabel.toolTip = freed == nil
                        ? "Could not measure the processes again, so this is the chats' average memory over the 3 seconds before the click."
                        : "Measured: the chats' average memory over the 3 seconds before the click, minus what their processes use now. Expected ~\(MemoryFormatting.bytes(estimate))."
                    lastAgentStopResult = AgentChatStopper.Result(ok: failure == nil, message: [savings, error]
                        .filter { !$0.isEmpty }.joined(separator: ". "))
                    update()
                }
            }
            // Clear both after a while, unless a newer action has replaced them.
            try? await Task.sleep(for: .seconds(Self.savedMessageDuration))
            if idleSavingsLabel.stringValue == savings {
                idleSavingsLabel.stringValue = ""
                idleSavingsLabel.toolTip = nil
            }
            if agentStatus.stringValue == error {
                agentStatus.stringValue = ""
                agentStatus.toolTip = nil
            }
            update()
        }
    }

    @objc private func stopAgentChat(_ sender: AgentStopButton) {
        guard let row = sender.row, let chat = row.chat, canStop(row),
              stoppingChats.insert(row.key).inserted else { return }
        lastAgentStopResult = nil
        // Freeze the host's 3-second average and its processes at the click, to measure what the stop frees.
        let key = Self.hostKey(row.host)
        let before = recentAverageFootprint(of: row.host, now: ProcessInfo.processInfo.systemUptime)
        let members = monitor.hostMembers(row.host)
        agentStatus.stringValue = "Stopping \(row.host.activity.provider == .codex ? "Codex" : "Claude") chat… Expected ~\(MemoryFormatting.bytes(before))"
        agentStatus.toolTip = "Expected: the chat's average memory over the 3 seconds before the click. The memory actually freed is measured after it stops."
        agentStatus.textColor = .secondaryLabelColor
        update()
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                AgentChatStopper.stop(host: row.host, chat: chat)
            }.value
            stoppingChats.remove(row.key)
            lastAgentStopResult = result
            let measuringText = result.ok ? result.message + " · Measuring…" : result.message
            agentStatus.stringValue = measuringText
            agentStatus.toolTip = result.ok ? "Expected ~\(MemoryFormatting.bytes(before)). Measuring what the chat's processes use now." : result.message
            agentStatus.textColor = result.ok ? .secondaryLabelColor : .systemRed
            update()
            monitor.refresh()
            guard result.ok else { return }
            let freed = await monitor.measureFreedMemory(before: [key: before], members: [key: members])
            // A newer action may have taken the status line meanwhile; leave it alone then.
            guard agentStatus.stringValue == measuringText else { return }
            let message = result.message + (freed.map { " · Freed \(MemoryFormatting.bytes($0))" }
                ?? " · Freed ~\(MemoryFormatting.bytes(before)) (estimate)")
            agentStatus.stringValue = message
            agentStatus.toolTip = freed == nil
                ? "Could not measure the processes again, so this is the chat's average memory over the 3 seconds before the click."
                : "Measured: the chat's average memory over the 3 seconds before the click, minus what its processes use now. Expected ~\(MemoryFormatting.bytes(before))."
            lastAgentStopResult = AgentChatStopper.Result(ok: true, message: message)
            update()
        }
    }

    private func activityText(for entry: ProcessEntry) -> String {
        let activity = visibleIdleActivity(for: entry)
        var labels: [String] = []
        if entry.canManuallyStopLocalhost {
            labels.append(entry.sample.listeningPorts.map { ":\($0)" }.joined(separator: ", ") +
                (entry.sample.portsTruncated ? ", …" : ""))
            labels.append("Local server · manual stop only")
        }
        if let development = entry.developmentActivity { labels.append(development.label) }
        if let activity, !entry.canManuallyStopEmulator { labels.append(activity.idleLabel) }
        if let tool = entry.developmentTool, monitor.canStopDevelopmentTool(entry) {
            labels.append("\(tool.name) · manual stop")
        }
        if let agent = entry.agentActivity, !entry.canManuallyStopEmulator { labels.append(agent.label) }
        if activity != nil,
           let opportunity = monitor.assistant.opportunities.first(where: { $0.id == entry.id }),
           let permission = monitor.assistant.grants[opportunity.identity] {
            labels.append(permission ? "Auto+force" : "Auto")
        }
        return labels.joined(separator: " · ")
    }

    /// Large rows explain where a process came from; so do idle developer helpers found among them.
    private func showsOrigin(_ entry: ProcessEntry, _ group: ProcessGroup) -> Bool {
        group == .large || (entry.developmentTool != nil && monitor.processOrigins[ProcessIdentity(entry.sample)] != nil)
    }

    /// Where the process came from, plus what the user can do themselves when the row has no action.
    private func originMessage(_ entry: ProcessEntry, _ group: ProcessGroup) -> String {
        let origin = (monitor.processOrigins[ProcessIdentity(entry.sample)] ?? .unavailable).message
        guard group == .large, let hint = LargeProcessHint.hint(for: entry) else { return origin }
        return "\(origin) \(hint)"
    }

    private func rowHeight(for entry: ProcessEntry, group: ProcessGroup) -> CGFloat {
        baseRowHeight(for: entry, group: group) + adviceHeight(for: ProcessIdentity(entry.sample))
    }

    private func baseRowHeight(for entry: ProcessEntry, group: ProcessGroup) -> CGFloat {
        let showsOrigin = showsOrigin(entry, group)
        if !showsOrigin, monitor.simulator(for: entry) != nil { return AppRowView.idleRowHeight }
        let activity = activityText(for: entry)
        if showsOrigin {
            let message = originMessage(entry, group)
            let detail = activity.isEmpty ? message : "\(message) · \(activity)"
            // Allow for the list's native scroller and cell padding when measuring wrapping.
            return AppRowView.singleRowHeight + 4 + wrappedDetailHeight(detail, width: PopoverLayout.contentWidth - 20)
        }
        return activity.isEmpty ? AppRowView.singleRowHeight : AppRowView.idleRowHeight
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if tableView === agentTable { return AgentRowView.rowHeight }
        guard processRows.indices.contains(row) else { return AppRowView.singleRowHeight }
        switch processRows[row] {
        case .header: return GroupHeaderView.rowHeight
        case let .entry(entry, group): return rowHeight(for: entry, group: group)
        }
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView === agentTable {
            guard agentRows.indices.contains(row) else { return nil }
            let entry = agentRows[row]
            let identifier = NSUserInterfaceItemIdentifier("agent-row")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? AgentRowView) ?? AgentRowView()
            cell.identifier = identifier
            let name = entry.host.activity.provider == .codex ? "Codex" : "Claude"
            let emptyLabel = entry.host.activity.connected ? "No observed chats" : "Unknown chat"
            cell.nameField.stringValue = "\(name) · \(entry.chat.map { String($0.id.prefix(12)) } ?? emptyLabel)"
            cell.nameField.toolTip = entry.chat?.id
            let idle = entry.chat?.idleSeconds(now: ProcessInfo.processInfo.systemUptime)
            var quietNote = ""
            if let chat = entry.chat, entry.host.activity.canStopUnknownClaudeChat(chat) {
                quietNote = unknownChatQuietSeconds(entry.host).map { " · quiet ~\(Int($0 / 60))m" } ?? " · checking activity…"
            }
            cell.activityField.stringValue = (entry.chat?.state.label ?? (entry.host.activity.connected ? "Host still running" : "Chat state unknown")) +
                (idle.map { " · inactive ~\(Int($0 / 60))m" } ?? "") + quietNote
            cell.activityField.textColor = entry.chat?.state == .working ? .systemYellow : .labelColor
            cell.detailField.stringValue = "PID \(entry.host.sample.pid) · \(MemoryFormatting.bytes(entry.host.footprintBytes)) host + workers"
            cell.detailField.toolTip = "This is the host's total memory, shared across its chats and workers."
            cell.stopButton.row = entry
            cell.stopButton.target = self
            cell.stopButton.action = #selector(stopAgentChat(_:))
            cell.stopButton.onTrackingChange = { [weak self] tracking in
                self?.isTrackingAction = tracking
                if !tracking { self?.update() }
            }
            cell.stopButton.title = stoppingChats.contains(entry.key) ? "Stopping…" : "Stop"
            let unknownChat = entry.chat.map { entry.host.activity.canStopUnknownClaudeChat($0) } == true
            cell.stopButton.isEnabled = !stoppingChats.contains(entry.key) && canStop(entry)
            cell.stopButton.toolTip = unknownChat ? (cell.stopButton.isEnabled
                    ? "Stop this chat's Claude worker. Its state is unknown, but its processes have been quiet for 2+ minutes."
                    : "This chat's state is unknown. Stop becomes available once its processes have been quiet for 2+ minutes.")
                : cell.stopButton.isEnabled ?
                (entry.host.activity.provider == .codex ? "Stop this chat's turn and background terminals, then detach it. Codex may retain memory until it unloads the thread." : "Stop this chat's Claude worker, including any ongoing work.") :
                "Individual Stop is unavailable. Enable the updated AI chat bridge and reopen the chat; unknown activity or missing turn information cannot be targeted."
            return cell
        }
        guard processRows.indices.contains(row) else { return nil }
        let entry: ProcessEntry, group: ProcessGroup
        switch processRows[row] {
        case let .header(title):
            let identifier = NSUserInterfaceItemIdentifier("group-header")
            let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? GroupHeaderView) ?? GroupHeaderView()
            cell.identifier = identifier
            cell.titleField.stringValue = title
            return cell
        case let .entry(rowEntry, rowGroup):
            entry = rowEntry
            group = rowGroup
        }
        if group == .actionable, let device = monitor.simulator(for: entry) {
            return simulatorCell(device, in: tableView)
        }
        let withOrigin = showsOrigin(entry, group)
        let identifier = NSUserInterfaceItemIdentifier("app-row")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? AppRowView) ?? AppRowView()
        cell.identifier = identifier
        cell.quitButton.target = self
        cell.quitButton.action = #selector(quitApp(_:))
        cell.quitButton.onTrackingChange = { [weak self] tracking in
            self?.isTrackingAction = tracking
            if !tracking { self?.update() }
        }
        let origin = monitor.processOrigins[ProcessIdentity(entry.sample)] ?? .unavailable
        cell.originField.isHidden = !withOrigin
        cell.originField.stringValue = withOrigin ? originMessage(entry, group) : ""
        cell.originField.toolTip = origin.evidence
        cell.nameField.stringValue = entry.blenderActivity.map { "\(entry.category.rawValue) — \($0.label)" } ?? "\(entry.category.rawValue) · \(entry.title)"
        if let development = entry.developmentActivity, development.kind == .headlessAndroidEmulator {
            cell.nameField.stringValue = "Android · \(development.deviceName ?? "emulator")"
        }
        cell.nameField.toolTip = "\(entry.title)\n\(entry.category.rawValue): \(entry.sample.path)"
        cell.detailField.stringValue = "PID \(entry.id)"
        cell.detailField.toolTip = entry.detail
        let opportunity = monitor.assistant.opportunities.first(where: { $0.id == entry.id })
        cell.activityField.stringValue = activityText(for: entry)
        cell.activityField.isHidden = cell.activityField.stringValue.isEmpty || withOrigin
        if entry.agentActivity?.connected == true,
           entry.agentActivity?.chats.contains(where: { $0.state == .working }) == true {
            cell.activityField.textColor = .systemYellow
        } else {
            cell.activityField.textColor = entry.canManuallyStopLocalhost || entry.developmentActivity?.blocksCleanup == false ||
                monitor.canStopDevelopmentTool(entry) ? .secondaryLabelColor : .systemRed
        }
        if let opportunity {
            cell.activityField.toolTip = "\(opportunity.reason)\n\(opportunity.activity.reason)\nCPU: \(opportunity.activity.cpuPercent.map { String(format: "%.2f%%", $0) } ?? "learning")\n\(entry.category.rawValue) · Low activity cannot detect unsaved work or waiting network tasks."
            if let status = entry.blenderActivity {
                cell.activityField.toolTip! += "\nBlender: \(status.label). Reports rendering, object/texture baking, fluid, cloth, physics-cache and Geometry Nodes bakes. Arbitrary scripts may not report activity."
            }
        } else if let activity = monitor.assistant.activity[entry.id] {
            cell.activityField.toolTip = activity.reason
        } else {
            cell.activityField.toolTip = nil
        }
        if let development = entry.developmentActivity {
            cell.activityField.toolTip = development.explanation + "\n" + (cell.activityField.toolTip ?? "")
        }
        if let tool = entry.developmentTool, monitor.canStopDevelopmentTool(entry) {
            cell.activityField.toolTip = tool.explanation + "\n" + (cell.activityField.toolTip ?? "")
        }
        if withOrigin {
            let detail = NSMutableAttributedString(string: originMessage(entry, group), attributes: [
                .font: NSFont.systemFont(ofSize: 11), .foregroundColor: NSColor.secondaryLabelColor,
            ])
            if !cell.activityField.stringValue.isEmpty {
                detail.append(NSAttributedString(string: " · \(cell.activityField.stringValue)", attributes: [
                    .font: NSFont.systemFont(ofSize: 11),
                    .foregroundColor: cell.activityField.textColor ?? NSColor.secondaryLabelColor,
                ]))
            }
            cell.originField.attributedStringValue = detail
            cell.originField.toolTip = [origin.evidence, cell.activityField.toolTip].compactMap { $0 }.joined(separator: "\n")
        }
        cell.memoryField.stringValue = MemoryFormatting.bytes(entry.memoryBytes)
        cell.memoryField.toolTip = entry.sample.footprintBytes == nil ? "Resident memory" : "Physical footprint, including compressed memory"
        cell.quitButton.entry = entry
        cell.quitButton.title = "Quit"
        cell.quitButton.toolTip = "Quit now (20-second force fallback). Right-click for separate automation permissions."
        let menu = NSMenu()
        let item = NSMenuItem(title: "Automation settings…", action: #selector(reviewAutomation(_:)), keyEquivalent: "")
        item.target = self
        item.representedObject = entry
        menu.addItem(item)
        cell.quitButton.menu = menu
        let cleanupEligible = displayedOpportunities.contains { $0.identity == ProcessIdentity(entry.sample) }
        cell.quitButton.isHidden = monitor.protectionReason(for: entry) != nil || !cleanupEligible
        if entry.canManuallyStopEmulator {
            cell.quitButton.title = "Stop emulator"
            cell.quitButton.toolTip = entry.developmentActivity?.explanation
            cell.quitButton.menu = nil
            cell.quitButton.isHidden = !monitor.canStopEmulator(entry)
        } else if entry.canManuallyStopGradle {
            cell.quitButton.title = "Stop Gradle"
            cell.quitButton.toolTip = "Stop this idle build daemon now. Its build cache can be recreated. Automatic cleanup has separate activity thresholds."
            cell.quitButton.isHidden = !monitor.canStopGradle(entry)
        } else if entry.canManuallyStopLocalhost {
            cell.quitButton.title = "Stop server"
            cell.quitButton.toolTip = "Stop this server and all ports it owns. Ongoing requests will end. Force quit after 20 seconds if it still owns a listed port."
            cell.quitButton.menu = nil
            cell.quitButton.isHidden = !monitor.canStopLocalhost(entry)
            cell.activityField.textColor = .secondaryLabelColor
            cell.activityField.toolTip = cell.quitButton.toolTip
        } else if let tool = entry.developmentTool, monitor.canStopDevelopmentTool(entry) {
            cell.quitButton.title = "Stop"
            cell.quitButton.toolTip = tool.explanation + " Idle for \(Int(IdleDevelopmentTool.minimumIdleSeconds / 60))+ minutes. RamCleaner checks it is still idle before stopping, and force quits after 20 seconds only if it stays idle."
            cell.quitButton.menu = nil
            cell.quitButton.isHidden = false
        }
        // Helpers their host starts again when needed say Restart: stopping them is how they restart.
        let comesBack = entry.developmentTool != nil || entry.canManuallyStopGradle ||
            advisorSuggestions[ProcessIdentity(entry.sample)]?.verdict == .restart
        if comesBack, !entry.canManuallyStopEmulator {
            let restartTitles = ["Quit": "Restart", "Stop": "Restart", "Stop Gradle": "Restart Gradle", "Stop server": "Restart server"]
            if let title = restartTitles[cell.quitButton.title] {
                cell.quitButton.title = title
                cell.quitButton.toolTip = "Stops it now; its app starts a fresh copy when it next needs it. " + (cell.quitButton.toolTip ?? "")
            }
        }
        // Large rows are context only; anything stoppable is listed under Can free.
        if group == .large { cell.quitButton.isHidden = true }
        cell.setQuitting(monitor.isQuitting(entry.sample), name: entry.title)
        applyAdvice(to: cell, identity: ProcessIdentity(entry.sample))
        cell.needsLayout = true
        return cell
    }

    private func simulatorCell(_ device: SimulatorDevice, in tableView: NSTableView) -> AppRowView {
        let identifier = NSUserInterfaceItemIdentifier("simulator-row")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: self) as? AppRowView) ?? AppRowView()
        cell.identifier = identifier
        cell.nameField.stringValue = "iOS Simulator · \(device.name)"
        cell.nameField.toolTip = "\(device.name) · \(device.runtime)\n\(device.id)"
        cell.detailField.stringValue = "\(device.processCount) processes"
        cell.detailField.toolTip = "PID \(device.root.pid) and its runtime services"
        let activity = monitor.simulatorActivity[device.id]
        cell.activityField.stringValue = "\(device.runtime) · \(activity?.label ?? "Booted")" + (activity?.autoShutdownNote.map { " · \($0)" } ?? "")
        cell.activityField.textColor = .secondaryLabelColor
        cell.activityField.isHidden = false
        let rates = activity.map { activity in
            String(format: "App CPU: %.1f%%", activity.appCPUPercent) +
                (activity.gpuPercent.map { String(format: " · Screen GPU: %.1f%%", $0) } ?? "") + "\n"
        } ?? ""
        cell.activityField.toolTip = rates + "In use means an app is working, the screen is updating, a debugger is attached, or the Simulator window is in front. Running unattended means it is still busy, but no app launch, UI test, flutter run, debugger or front window was seen for 10+ minutes. iOS background services are ignored.\nRamCleaner shuts down a simulator after 10 idle minutes, unless one of these was seen in that time.\nShutdown ends apps and tests running inside this simulator."
        cell.originField.isHidden = true
        cell.memoryField.stringValue = MemoryFormatting.bytes(device.memoryBytes)
        cell.memoryField.toolTip = "Total runtime process footprints, including compressed memory; resident memory is used when footprint is unavailable. Shared simulator host services are excluded."
        cell.quitButton.entry = nil
        cell.quitButton.simulator = device
        cell.quitButton.title = "Shut down"
        cell.quitButton.toolTip = "Shut down this simulator and its apps using Xcode. Device data is preserved."
        cell.quitButton.menu = nil
        cell.quitButton.target = self
        cell.quitButton.action = #selector(shutdownSimulator(_:))
        cell.quitButton.onTrackingChange = { [weak self] tracking in
            self?.isTrackingAction = tracking
            if !tracking { self?.update() }
        }
        cell.quitButton.isHidden = false
        cell.setQuitting(monitor.isQuitting(device.root), name: device.name)
        applyAdvice(to: cell, identity: ProcessIdentity(device.root))
        cell.needsLayout = true
        return cell
    }

    @objc private func shutdownSimulator(_ sender: AppQuitButton) {
        guard let device = sender.simulator else { return }
        monitor.shutdownSimulator(device)
    }

    @objc private func refresh() { monitor.refresh(userInitiated: true) }
    @objc private func quitApp(_ sender: AppQuitButton) {
        guard let entry = sender.entry else { return }
        if entry.canManuallyStopEmulator { monitor.stopEmulator(entry) }
        else if entry.canManuallyStopGradle { monitor.stopGradle(entry) }
        else if entry.canManuallyStopLocalhost { monitor.stopLocalhost(entry) }
        else if entry.developmentTool != nil { monitor.stopDevelopmentTool(entry) }
        else { monitor.quit(entry) }
    }

    @objc private func reviewAutomation(_ sender: NSMenuItem) {
        guard let entry = sender.representedObject as? ProcessEntry else { return }
        let alert = NSAlert()
        alert.messageText = "Automation for \(entry.category.rawValue) PID \(entry.id)"
        alert.informativeText = "\(entry.title)\n\(entry.detail)\n\nAutomatic actions happen only under memory pressure after all idle, memory, and score thresholds are met. Unsaved work or waiting agent tasks may be lost. Its host may restart it."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Apply Automation Settings")
        let automation = NSView(frame: NSRect(x: 0, y: 0, width: 390, height: 76))
        let allow = NSButton(checkboxWithTitle: "Allow automatic Stop for this process", target: nil, action: nil)
        let force = NSButton(checkboxWithTitle: "Also allow Force Stop after 20 seconds", target: nil, action: nil)
        let key = ProcessIdentity(entry.sample)
        allow.state = monitor.assistant.grants[key] == nil ? .off : .on
        force.state = monitor.assistant.grants[key] == true ? .on : .off
        let canAllow = entry.cleanupSafetyReason != nil
        allow.isEnabled = canAllow
        force.isEnabled = canAllow
        allow.frame = NSRect(x: 0, y: 48, width: 390, height: 22)
        force.frame = NSRect(x: 0, y: 24, width: 390, height: 22)
        let scope = label("Only this process instance; permission expires on exit/restart.", size: 10)
        scope.frame = NSRect(x: 0, y: 0, width: 390, height: 20)
        [allow, force, scope].forEach(automation.addSubview)
        alert.accessoryView = automation
        let result = alert.runModal()
        if result == .alertSecondButtonReturn {
            if allow.state == .on { monitor.assistant.allow(entry, force: force.state == .on) }
            else { monitor.assistant.revoke(entry) }
            monitor.actionMessage = allow.state == .on ? "Automation allowed for PID \(entry.id) until it exits." : "Automation revoked for PID \(entry.id)."
            monitor.updateAssistantSettings()
        }
    }

    @objc private func showSettings(_ sender: NSButton) {
        let menu = NSMenu()
        func item(_ title: String, action: Selector, checked: Bool? = nil) {
            let entry = NSMenuItem(title: title, action: action, keyEquivalent: "")
            entry.target = self
            if let checked { entry.state = checked ? .on : .off }
            menu.addItem(entry)
        }
        item("Memory pressure notifications", action: #selector(toggleAlerts), checked: monitor.alertsEnabled)
        item("Launch at login", action: #selector(toggleLogin), checked: monitor.loginEnabled)
        menu.addItem(.separator())
        item("Save historical data", action: #selector(toggleHistory), checked: monitor.historyRecordingEnabled)
        item(monitor.historyError == nil ? "Historical data…" : "Historical data (save error)…", action: #selector(showHistory))
        item("Export history…", action: #selector(exportHistory))
        item("Delete saved history…", action: #selector(clearHistory))
        menu.addItem(.separator())
        item("Claude analysis…", action: #selector(showClaudeSettings))
        item("Optimization settings…", action: #selector(showAssistantSettings))
        item("Snooze optimization for 15 minutes", action: #selector(snoozeAssistant))
        item("Revoke all automation permissions", action: #selector(revokeAutomation))
        item("Recent automatic actions…", action: #selector(showAssistantActions))
        menu.addItem(.separator())
        item("Enable AI chat bridge…", action: #selector(enableAgentBridge))
        item("Disable AI chat bridge…", action: #selector(disableAgentBridge))
        menu.addItem(.separator())
        item("Quit RamCleaner", action: #selector(quitMonitor))
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height), in: sender)
    }
    @objc private func toggleAlerts() { monitor.setAlertsEnabled(!monitor.alertsEnabled) }
    @objc private func toggleLogin() { monitor.setLoginEnabled(!monitor.loginEnabled) }
    @objc private func quitMonitor() { NSApp.terminate(nil) }
    @objc private func snoozeAssistant() {
        monitor.assistant.snooze()
        monitor.recordHistoryEvent(HistoryEvent(kind: .settingsChanged, message: "Optimization snoozed for 15 minutes."))
        monitor.onUpdate?()
    }
    @objc private func revokeAutomation() { monitor.assistant.revokeAll(); monitor.updateAssistantSettings() }
    @objc private func toggleHistory() { monitor.setHistoryRecordingEnabled(!monitor.historyRecordingEnabled) }
    @objc private func showHistory() {
        Task {
            do {
                let summary = try await monitor.historySummary()
                let alert = NSAlert()
                alert.messageText = "Historical RAM data"
                var lines = [monitor.historyRecordingEnabled ? "Recording is enabled." : "Recording is paused.",
                    "\(summary.samples) samples and \(summary.events) events saved.",
                    "\(MemoryFormatting.bytes(UInt64(summary.compressedPayloadBytes))) of compressed records."]
                if let oldest = summary.oldest {
                    lines.append("Since \(DateFormatter.localizedString(from: oldest, dateStyle: .medium, timeStyle: .short)).")
                }
                if let peak = summary.peakUsedBytes { lines.append("Peak RAM used: \(MemoryFormatting.bytes(peak)).") }
                if let mean = summary.averageUsedBytes { lines.append("Average sampled RAM used: \(MemoryFormatting.bytes(UInt64(mean))).") }
                let pressured = (summary.pressureSampleCounts["warning"] ?? 0) + (summary.pressureSampleCounts["critical"] ?? 0)
                lines.append("\(pressured) samples under warning/critical pressure.")
                lines.append("\nSamples are saved about every 30 seconds and on pressure changes. Cleanup events and rule settings are saved separately. Retention: up to 30 days or 128 MiB of compressed records; older records expire first. Data stays on this Mac.")
                if let error = monitor.historyError { lines.append("\nSaving error: \(error)") }
                alert.informativeText = lines.joined(separator: "\n")
                alert.addButton(withTitle: "Done")
                alert.addButton(withTitle: "Export…")
                alert.addButton(withTitle: "Show Folder")
                switch alert.runModal() {
                case .alertSecondButtonReturn: exportHistory()
                case .alertThirdButtonReturn: NSWorkspace.shared.open(HistoryStore.directory)
                default: break
                }
            } catch { showHistoryError(error) }
        }
    }
    @objc private func exportHistory() {
        let panel = NSSavePanel()
        panel.title = "Export RAM history"
        panel.nameFieldStringValue = "RamCleaner-history.jsonl"
        panel.allowedContentTypes = [UTType(filenameExtension: "jsonl") ?? .plainText]
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            do {
                try await monitor.exportHistory(to: url)
                NSWorkspace.shared.activateFileViewerSelecting([url])
            } catch { showHistoryError(error) }
        }
    }
    @objc private func clearHistory() {
        let alert = NSAlert()
        alert.messageText = "Delete saved RAM history?"
        alert.informativeText = "This deletes all saved samples and events. Recording will continue if Save historical data is enabled."
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Delete History")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        Task {
            do { try await monitor.clearHistory(); monitor.actionMessage = "Saved RAM history deleted." }
            catch { showHistoryError(error) }
        }
    }
    private func showHistoryError(_ error: Error) {
        let alert = NSAlert()
        alert.messageText = "Historical data unavailable"
        alert.informativeText = error.localizedDescription
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Done")
        alert.runModal()
    }
    @objc private func showClaudeSettings() {
        let advisor = monitor.advisor
        let alert = NSAlert()
        alert.messageText = "Claude analysis"
        alert.informativeText = """
        Each time you open RamCleaner, it sends a summary of your largest processes to Claude through the Anthropic API \
        and shows a verdict and explanation on each row. It runs at most once every 5 minutes, at about 5¢ per analysis \
        on your API account.

        Sent: app and process names, executable names, project folders (home folder shown as ~), listening ports, \
        memory, CPU, idle time and memory pressure. Not sent: PIDs, file contents, environment variables or \
        command-line arguments.

        Claude never stops anything by itself. Stopping uses RamCleaner's existing buttons and safety checks.
        """
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 380, height: 78))
        let keyField = NSSecureTextField(frame: NSRect(x: 0, y: 48, width: 380, height: 24))
        keyField.placeholderString = advisor.hasKey ? "Saved in Keychain. Paste a new key to replace it." : "Claude API key (sk-ant-…)"
        keyField.setAccessibilityLabel("Claude API key")
        let auto = NSButton(checkboxWithTitle: "Analyze automatically when RamCleaner opens", target: nil, action: nil)
        auto.frame = NSRect(x: 0, y: 18, width: 380, height: 22)
        auto.state = advisor.autoAnalyze ? .on : .off
        let hint = label("Create a key at platform.claude.com › API keys.", size: 10, color: .secondaryLabelColor)
        hint.frame = NSRect(x: 0, y: 0, width: 380, height: 16)
        [keyField, auto, hint].forEach(view.addSubview)
        alert.accessoryView = view
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        if advisor.hasKey { alert.addButton(withTitle: "Remove Key") }
        alert.window.initialFirstResponder = keyField
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            let newKey = keyField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !newKey.isEmpty, !advisor.setKey(newKey) {
                monitor.actionMessage = "Could not save the Claude API key to the Keychain."
                return
            }
            advisor.autoAnalyze = auto.state == .on
            monitor.actionMessage = advisor.enabled ? "Claude analysis is on." : "Claude analysis is off."
            monitor.restartAdvisor()
        case .alertThirdButtonReturn:
            _ = advisor.setKey(nil)
            monitor.actionMessage = "Claude API key removed."
            monitor.restartAdvisor()
        default:
            break
        }
    }

    @objc private func showAssistantActions() {
        let alert = NSAlert()
        alert.messageText = "Recent automatic actions"
        alert.informativeText = monitor.assistant.recentActions.isEmpty
            ? "No automatic actions this session. Right-click Quit in the process list for automation settings."
            : monitor.assistant.recentActions.joined(separator: "\n\n")
        alert.addButton(withTitle: "Done")
        alert.runModal()
    }
    @objc private func showAssistantSettings() {
        let assistant = monitor.assistant
        let alert = NSAlert()
        alert.messageText = "Optimization settings"
        alert.informativeText = "Score = observed idle minutes × memory in MiB. Higher scores rank first. All three thresholds must be met. Popups and automation trigger only under warning/critical memory pressure. Automation requires a separate grant for each process instance."
        let view = NSView(frame: NSRect(x: 0, y: 0, width: 410, height: 226))
        func checkbox(_ title: String, value: Bool, y: CGFloat) -> NSButton {
            let button = NSButton(checkboxWithTitle: title, target: nil, action: nil)
            button.frame = NSRect(x: 0, y: y, width: 410, height: 22)
            button.state = value ? .on : .off
            view.addSubview(button)
            return button
        }
        let enabled = checkbox("Optimization enabled", value: assistant.enabled, y: 200)
        let popups = checkbox("Show recommendation popups", value: assistant.popupsEnabled, y: 174)
        let auto = checkbox("Automatically stop explicitly allowed processes", value: assistant.automaticEnabled, y: 148)
        func input(_ title: String, value: Double, y: CGFloat) -> NSTextField {
            let name = label(title)
            name.frame = NSRect(x: 0, y: y + 3, width: 278, height: 20)
            view.addSubview(name)
            let field = NSTextField(string: String(format: "%.0f", value))
            field.frame = NSRect(x: 286, y: y, width: 120, height: 24)
            field.setAccessibilityLabel(title)
            view.addSubview(field)
            return field
        }
        let idle = input("Minimum observed idle (minutes)", value: assistant.thresholds.idleMinutes, y: 108)
        let memory = input("Minimum memory (MiB)", value: assistant.thresholds.memoryMiB, y: 76)
        let score = input("Minimum score (MiB × minutes)", value: assistant.thresholds.score, y: 44)
        let help = label("Display and automation share idle rules that tolerate minor background work.", size: 10)
        help.frame = NSRect(x: 0, y: 8, width: 410, height: 24)
        view.addSubview(help)
        alert.accessoryView = view
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Save")
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        guard let idleValue = Double(idle.stringValue), (1...1440).contains(idleValue),
              let memoryValue = Double(memory.stringValue), (16...131072).contains(memoryValue),
              let scoreValue = Double(score.stringValue), (16...1_000_000_000).contains(scoreValue) else {
            monitor.actionMessage = "Settings not saved. Use idle 1–1440 min, memory 16–131072 MiB, score 16–1000000000."
            return
        }
        assistant.enabled = enabled.state == .on
        assistant.popupsEnabled = popups.state == .on
        assistant.automaticEnabled = auto.state == .on
        assistant.thresholds = AssistantThresholds(idleMinutes: idleValue, memoryMiB: memoryValue, score: scoreValue)
        monitor.updateAssistantSettings()
    }

}

private struct AgentChatRow: Sendable {
    let host: AgentHostSummary
    let chat: AgentChat?
    var key: String { "\(host.sample.pid):\(host.sample.startSeconds):\(host.sample.startMicroseconds):\(chat?.id ?? "")" }
}

private final class AgentStopButton: NSButton {
    var row: AgentChatRow?
    var onTrackingChange: ((Bool) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        onTrackingChange?(true)
        defer { onTrackingChange?(false) }
        super.mouseDown(with: event)
    }
}

private final class AgentRowView: NSTableCellView {
    static let rowHeight: CGFloat = 46
    let nameField = label("", size: 12, weight: .medium)
    let activityField = label("", size: 11)
    let detailField = label("", size: 10, color: .secondaryLabelColor)
    let stopButton = AgentStopButton(title: "Stop", target: nil, action: nil)

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: PopoverLayout.contentWidth - 5, height: Self.rowHeight))
        stopButton.bezelStyle = .rounded
        stopButton.controlSize = .small
        [nameField, activityField, detailField, stopButton].forEach(addSubview)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UI") }
    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }
    override func layout() {
        super.layout()
        let detailWidth = ceil((detailField.stringValue as NSString).size(withAttributes: [
            .font: detailField.font ?? NSFont.systemFont(ofSize: 10),
        ]).width) + 4
        let detailX = bounds.width - 96 - detailWidth
        nameField.frame = NSRect(x: 0, y: 25, width: max(0, detailX - 12), height: 18)
        detailField.frame = NSRect(x: detailX, y: 27, width: detailWidth, height: 14)
        activityField.frame = NSRect(x: 0, y: 7, width: max(0, bounds.width - 92), height: 16)
        stopButton.frame = NSRect(x: bounds.width - 84, y: 20, width: 80, height: 24)
    }
}

private final class GroupHeaderView: NSTableCellView {
    static let rowHeight: CGFloat = 26
    let titleField = label("", size: 11, weight: .semibold, color: .secondaryLabelColor)

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: PopoverLayout.contentWidth - 5, height: Self.rowHeight))
        addSubview(titleField)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UI") }
    override func layout() {
        super.layout()
        titleField.frame = NSRect(x: 0, y: 2, width: max(0, bounds.width - 4), height: 16)
    }
}

private final class AppQuitButton: NSButton {
    var entry: ProcessEntry?
    var simulator: SimulatorDevice?
    var onTrackingChange: ((Bool) -> Void)?
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
    override func mouseDown(with event: NSEvent) {
        onTrackingChange?(true)
        defer { onTrackingChange?(false) }
        super.mouseDown(with: event)
    }
}

private final class AppRowView: NSTableCellView {
    static let singleRowHeight: CGFloat = 28
    static let idleRowHeight: CGFloat = 46
    let nameField = label("", size: 12, weight: .medium)
    let detailField = label("", size: 10, color: .secondaryLabelColor)
    let activityField = label("", size: 10, color: .systemRed)
    let originField = NSTextField(wrappingLabelWithString: "")
    let adviceField = NSTextField(wrappingLabelWithString: "")
    var adviceHeight: CGFloat = 0
    let memoryField = label("", size: 12, weight: .medium)
    let quitButton = AppQuitButton(title: "Quit", target: nil, action: nil)
    let quitSpinner = NSProgressIndicator()

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 395, height: Self.singleRowHeight))
        memoryField.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        memoryField.alignment = .right
        quitButton.bezelStyle = .rounded
        quitButton.controlSize = .small
        originField.font = .systemFont(ofSize: 11)
        originField.textColor = .secondaryLabelColor
        originField.maximumNumberOfLines = 0
        originField.lineBreakMode = .byWordWrapping
        originField.isHidden = true
        adviceField.font = .systemFont(ofSize: 11)
        adviceField.maximumNumberOfLines = 0
        adviceField.lineBreakMode = .byWordWrapping
        adviceField.isHidden = true
        quitSpinner.style = .spinning
        quitSpinner.controlSize = .small
        quitSpinner.isIndeterminate = true
        quitSpinner.isDisplayedWhenStopped = false
        quitSpinner.isHidden = true
        [nameField, detailField, activityField, originField, adviceField, memoryField, quitButton, quitSpinner].forEach(addSubview)
        needsLayout = true
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UI") }

    func setQuitting(_ quitting: Bool, name: String) {
        quitButton.isEnabled = !quitting
        quitSpinner.isHidden = !quitting
        if quitting {
            quitButton.isHidden = true
            quitSpinner.setAccessibilityLabel("Quitting \(name)")
            quitSpinner.toolTip = "Waiting for \(name) to exit…"
            quitSpinner.startAnimation(nil)
        } else {
            quitSpinner.stopAnimation(nil)
        }
    }

    override func setFrameSize(_ newSize: NSSize) {
        super.setFrameSize(newSize)
        needsLayout = true
    }

    override func layout() {
        super.layout()
        // Native table styles inset cells; place actions relative to the actual cell width.
        let right = bounds.width
        let titleY = bounds.height - Self.singleRowHeight + 5
        let buttonWidth: CGFloat
        switch quitButton.title {
        case "Stop emulator", "Restart Gradle", "Restart server": buttonWidth = 94
        case "Stop Gradle", "Stop server", "Shut down": buttonWidth = 84
        case "Restart": buttonWidth = 62
        default: buttonWidth = 52
        }
        let quitWidth: CGFloat = quitButton.isHidden && quitSpinner.isHidden ? 0 : buttonWidth + 10
        let actionWidth: CGFloat = quitWidth
        let memoryRight = right - actionWidth - 4
        let detailWidth = ceil((detailField.stringValue as NSString).size(withAttributes: [
            .font: detailField.font ?? NSFont.systemFont(ofSize: 10),
        ]).width
            + 4)
        let detailX = memoryRight - 74 - 8 - detailWidth
        nameField.frame = NSRect(x: 0, y: titleY, width: max(0, detailX - 8), height: 18)
        detailField.frame = NSRect(x: detailX, y: titleY + 2, width: detailWidth, height: 14)
        let advice = adviceField.isHidden ? 0 : adviceHeight
        let lift = advice > 0 ? advice + 2 : 0
        adviceField.frame = NSRect(x: 0, y: 4, width: max(0, right - 4), height: advice)
        activityField.frame = NSRect(x: 0, y: 4 + lift, width: max(0, memoryRight), height: 14)
        memoryField.frame = NSRect(x: memoryRight - 74, y: titleY, width: 74, height: 18)
        quitButton.frame = NSRect(x: right - buttonWidth - 4, y: titleY - 3, width: buttonWidth, height: 24)
        quitSpinner.frame = NSRect(x: right - 38, y: titleY + 1, width: 16, height: 16)
        originField.frame = NSRect(x: 0, y: 4 + lift, width: max(0, right - 4),
                                   height: max(0, bounds.height - Self.singleRowHeight - 4 - lift))
    }
}

private final class MemoryCardView: FlippedView {
    var snapshot: MemorySnapshot? { didSet { detailsButton.isEnabled = snapshot != nil } }
    var processReading: ProcessMemoryReading?
    let processChart = ProcessMemoryChart()
    private let detailsButton = NSButton(title: "Memory details ›", target: nil, action: nil)
    private var detailsPopover: NSPopover?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        detailsButton.target = self
        detailsButton.action = #selector(showDetails)
        detailsButton.bezelStyle = .inline
        detailsButton.isBordered = false
        detailsButton.alignment = .right
        detailsButton.font = .systemFont(ofSize: 10)
        detailsButton.isEnabled = false
        detailsButton.toolTip = "Show the measured RAM breakdown and process coverage."
        addSubview(detailsButton)
        processChart.frame = NSRect(x: 14, y: 138, width: frameRect.width - 28, height: ProcessMemoryChart.preferredHeight)
        processChart.autoresizingMask = [.width]
        addSubview(processChart)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UI") }

    override func layout() {
        super.layout()
        detailsButton.frame = NSRect(x: bounds.width - 132, y: 53, width: 118, height: 22)
        let chartHeight = max(0, bounds.height - 152)
        processChart.isHidden = chartHeight < 150
        processChart.frame = NSRect(x: 14, y: 138, width: bounds.width - 28, height: chartHeight)
    }

    @objc private func showDetails() {
        guard let snapshot else { return }
        detailsPopover?.close()
        let popover = NSPopover()
        popover.behavior = .semitransient
        popover.contentViewController = MemoryDetailsController(snapshot: snapshot, reading: processReading)
        detailsPopover = popover
        if window != nil { popover.show(relativeTo: detailsButton.bounds, of: detailsButton, preferredEdge: .maxY) }
    }

    /// Exercise the native details action in the existing UI smoke check.
    func validateDetails() -> Bool {
        guard snapshot != nil, bounds.contains(detailsButton.frame), detailsButton.isEnabled else { return false }
        detailsButton.performClick(nil)
        defer { detailsPopover?.close() }
        guard let controller = detailsPopover?.contentViewController as? MemoryDetailsController else { return false }
        return controller.view.subviews.allSatisfy { controller.view.bounds.contains($0.frame) }
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.labelColor.withAlphaComponent(0.04).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: 12, yRadius: 12).fill()
        guard let value = snapshot else { text("Reading memory…", x: 14, y: 14); return }
        value.pressure.color.setFill()
        NSBezierPath(ovalIn: NSRect(x: 14, y: 18, width: 8, height: 8)).fill()
        text(value.pressure.title, x: 28, y: 13, size: 12, weight: .medium)
        text("\(Int(value.fractionUsed * 100))% used", x: bounds.width - 83, y: 14, size: 11, color: .secondaryLabelColor)
        text("\(MemoryFormatting.bytes(value.used))", x: 14, y: 40, size: 30, weight: .semibold)
        text("of \(MemoryFormatting.bytes(value.total))", x: 158, y: 56, size: 13, color: .secondaryLabelColor)
        NSColor.labelColor.withAlphaComponent(0.08).setFill()
        let barWidth = bounds.width - 28
        NSBezierPath(roundedRect: NSRect(x: 14, y: 87, width: barWidth, height: 6), xRadius: 3, yRadius: 3).fill()
        value.pressure.color.setFill()
        NSBezierPath(roundedRect: NSRect(x: 14, y: 87, width: barWidth * value.fractionUsed, height: 6), xRadius: 3, yRadius: 3).fill()
        let metrics: [(String, String)] = [
            ("Compressed", MemoryFormatting.bytes(value.compressed)),
            ("Swap", value.swapUsed.map(MemoryFormatting.bytes) ?? "Unavailable"),
            ("File cache", MemoryFormatting.bytes(value.cached)),
        ]
        for (index, metric) in metrics.enumerated() {
            let (name, amount) = metric
            let x: CGFloat = 14 + CGFloat(index) * barWidth / 3
            let nameWidth = ceil((name as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 10)]).width)
            text(name, x: x, y: 111, size: 10, color: .secondaryLabelColor)
            text(amount, x: x + nameWidth + 6, y: 108, size: 12, weight: .medium)
        }
        toolTip = "Estimated system RAM used. Open Memory details for the full breakdown."
        setAccessibilityElement(false)
        setAccessibilityRole(.group)
        setAccessibilityLabel("\(value.pressure.title). \(MemoryFormatting.bytes(value.used)) of \(MemoryFormatting.bytes(value.total)) used, estimated. " + metrics.map { $0.0 + " " + $0.1 }.joined(separator: ". ") + ". Open Memory details for the system breakdown.")
    }

    private func text(_ value: String, x: CGFloat, y: CGFloat, size: CGFloat = 12,
                      weight: NSFont.Weight = .regular, color: NSColor = .labelColor) {
        (value as NSString).draw(at: NSPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
    }
}

private final class MemoryDetailsController: NSViewController {
    private let snapshot: MemorySnapshot
    private let reading: ProcessMemoryReading?

    init(snapshot: MemorySnapshot, reading: ProcessMemoryReading?) {
        self.snapshot = snapshot
        self.reading = reading
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UI") }

    override func loadView() {
        view = FlippedView(frame: NSRect(x: 0, y: 0, width: 360, height: 414))
        preferredContentSize = view.frame.size
        let title = label("Memory details", size: 14, weight: .semibold)
        title.frame = NSRect(x: 16, y: 14, width: 328, height: 22)
        view.addSubview(title)
        let accounting = snapshot.accounting
        let negative = (accounting?.counterExcess ?? 0) > 0
        let metrics: [(String, UInt64?, Bool)] = [
            ("Used RAM (estimated)", snapshot.used, false),
            ("Apps & services (anonymous)", snapshot.anonymous, false),
            ("System (wired)", snapshot.wired, false),
            ("Compressed", snapshot.compressed, false),
            ("Boot reserved", snapshot.bootReserved, false),
            (negative ? "Counter difference*" : "Other physical*",
             negative ? accounting?.counterExcess : accounting?.otherPhysical, negative),
            ("File cache", snapshot.cached, false),
            ("Free", snapshot.free, false),
            ("Swap", snapshot.swapUsed, false),
        ]
        for (index, metric) in metrics.enumerated() {
            let (name, bytes, negative) = metric
            let y: CGFloat = 49 + CGFloat(index) * 24 + (index >= 6 ? 12 : 0)
            let nameField = label(name, size: 11, color: .secondaryLabelColor)
            nameField.frame = NSRect(x: 16, y: y, width: 216, height: 18)
            let amount = bytes.map { (negative ? "−" : "") + MemoryFormatting.bytes($0) } ?? "Unavailable"
            let amountField = label(amount, size: 11, weight: index == 0 ? .semibold : .regular)
            amountField.alignment = .right
            amountField.frame = NSRect(x: 232, y: y, width: 112, height: 18)
            let exact = bytes.map { (negative ? "−" : "") + "\($0) bytes" } ?? "Measurement unavailable"
            nameField.toolTip = exact
            amountField.toolTip = exact
            amountField.setAccessibilityLabel(name + ": " + amount + ", " + exact)
            view.addSubview(nameField)
            view.addSubview(amountField)
        }
        let explanation = NSTextField(wrappingLabelWithString: "*Calculated remainder after the measured categories. Complete ownership is unavailable. Hover a value for exact bytes.")
        explanation.font = .systemFont(ofSize: 10)
        explanation.textColor = .secondaryLabelColor
        explanation.frame = NSRect(x: 16, y: 291, width: 328, height: 42)
        explanation.toolTip = SystemMemoryAccounting.explanation
        view.addSubview(explanation)
        let coverage: String
        if let reading {
            coverage = "Processes: \(reading.samples.count) of \(reading.listedCount) readable\n\(reading.unreadableCount) unreadable or exited · \(reading.footprintFallbackCount) resident fallbacks"
        } else {
            coverage = "Process inventory unavailable"
        }
        let coverageField = NSTextField(wrappingLabelWithString: coverage + "\nProcess totals use different accounting from system RAM.")
        coverageField.font = .systemFont(ofSize: 10)
        coverageField.textColor = .secondaryLabelColor
        coverageField.frame = NSRect(x: 16, y: 348, width: 328, height: 50)
        view.addSubview(coverageField)
    }
}
