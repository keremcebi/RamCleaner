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
        case memory, chats, highMemory, cleanup
        var title: String {
            switch self {
            case .memory: return "Memory"
            case .chats: return "AI chats"
            case .highMemory: return "High memory"
            case .cleanup: return "Cleanup"
            }
        }
        var previewName: String {
            switch self {
            case .memory: return "memory"
            case .chats: return "chats"
            case .highMemory: return "high-memory"
            case .cleanup: return "cleanup"
            }
        }
    }
    private let tabs = NSSegmentedControl()
    private var selectedSection: Section = .memory
    private let emptyState = label("", size: 12, color: .secondaryLabelColor)
    private let memoryCard = MemoryCardView(frame: NSRect(x: 20, y: 0, width: PopoverLayout.contentWidth,
                                                        height: ProcessMemoryChart.preferredHeight + 152))
    private let table = NSTableView()
    private let scroll = NSScrollView()
    private let highMemoryHeading = label("Processes over 500 MB", size: 13, weight: .semibold)
    private let highMemoryTable = NSTableView()
    private let highMemoryScroll = NSScrollView()
    private let highMemoryPageField = label("", size: 10, color: .secondaryLabelColor)
    private let highMemoryPreviousPage = NSButton()
    private let highMemoryNextPage = NSButton()
    private var highMemoryPageIndex = 0
    private let highMemoryPageSize = 10
    private let processHeading = label("Cleanup", size: 13, weight: .semibold)
    private let agentHeading = label("AI chats", size: 13, weight: .semibold)
    private let agentTable = NSTableView()
    private let agentScroll = NSScrollView()
    private let agentStatus = label("", size: 10, color: .secondaryLabelColor)
    private var agentRows: [AgentChatRow] = []
    private var stoppingChats: Set<String> = []
    private var lastAgentStopResult: AgentChatStopper.Result?
    private let stopIdleChatsButton = NSButton(title: "Stop idle 10m+", target: nil, action: nil)
    private var idleChatStopTargets: [AgentChatRow] = []
    private static let idleChatStopMinimumSeconds: TimeInterval = 600
    var agentStopDidSucceed: Bool? { lastAgentStopResult?.ok }
    private let refreshButton = NSButton()
    private let refreshSpinner = NSProgressIndicator()
    private let pageField = label("", size: 10, color: .secondaryLabelColor)
    private let previousPage = NSButton()
    private let nextPage = NSButton()
    private var pageIndex = 0
    private let pageSize = 10
    private var processRows: [ProcessEntry] = []
    private var highMemoryRows: [ProcessEntry] = []
    private var isTrackingAction = false
    private let actionStatus = NSTextField(wrappingLabelWithString: "")
    private var displayedOpportunities: [OptimizationOpportunity] {
        monitor.cleanupOpportunities
    }
    private var displayedProcesses: [ProcessEntry] {
        let candidates = displayedOpportunities.map(\.entry)
        let identities = Set(candidates.map { ProcessIdentity($0.sample) })
        return monitor.manualSimulators.map(\.entry) + candidates + (monitor.manualGradleDaemons + monitor.manualEmulators + monitor.manualLocalhosts)
            .filter { !identities.contains(ProcessIdentity($0.sample)) }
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
        content.addSubview(agentHeading)
        configureTable(agentTable, in: agentScroll)
        content.addSubview(agentScroll)
        content.addSubview(agentStatus)
        stopIdleChatsButton.bezelStyle = .rounded
        stopIdleChatsButton.controlSize = .small
        stopIdleChatsButton.target = self
        stopIdleChatsButton.action = #selector(stopIdleAgentChats)
        content.addSubview(stopIdleChatsButton)
        add(highMemoryHeading, NSRect(x: 20, y: 253, width: PopoverLayout.contentWidth, height: 26))
        configureTable(highMemoryTable, in: highMemoryScroll)
        content.addSubview(highMemoryScroll)
        highMemoryPreviousPage.image = NSImage(systemSymbolName: "chevron.left", accessibilityDescription: "Previous processes over 500 MB")
        highMemoryPreviousPage.isBordered = false
        highMemoryPreviousPage.target = self
        highMemoryPreviousPage.action = #selector(showPreviousHighMemoryPage)
        add(highMemoryPreviousPage, NSRect(x: 20, y: 0, width: 26, height: 22))
        highMemoryNextPage.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: "Next processes over 500 MB")
        highMemoryNextPage.isBordered = false
        highMemoryNextPage.target = self
        highMemoryNextPage.action = #selector(showNextHighMemoryPage)
        add(highMemoryNextPage, NSRect(x: PopoverLayout.width - 46, y: 0, width: 26, height: 22))
        highMemoryPageField.alignment = .center
        add(highMemoryPageField, NSRect(x: 70, y: 0, width: PopoverLayout.width - 140, height: 16))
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
        rebuildHighMemoryRows()
        rebuildProcessRows()
        updateAgentChats()
        agentTable.reloadData()
        highMemoryTable.reloadData()
        table.reloadData()
        highMemoryTable.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<highMemoryRows.count))
        table.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<processRows.count))
        layoutContent()
    }

    private func rebuildHighMemoryRows() {
        let ordered = monitor.highMemoryProcesses
        highMemoryPageIndex = min(highMemoryPageIndex, max(0, (ordered.count - 1) / highMemoryPageSize))
        let start = min(highMemoryPageIndex * highMemoryPageSize, ordered.count)
        let end = min(start + highMemoryPageSize, ordered.count)
        highMemoryRows = Array(ordered[start..<end])
        highMemoryPreviousPage.isEnabled = highMemoryPageIndex > 0
        highMemoryNextPage.isEnabled = end < ordered.count
        highMemoryPageField.stringValue = ordered.isEmpty ? "" : "\(start + 1)–\(end) of \(ordered.count) processes"
        let totalBytes = ordered.reduce(UInt64(0)) { total, entry in
            let (sum, overflow) = total.addingReportingOverflow(entry.memoryBytes)
            return overflow ? .max : sum
        }
        highMemoryHeading.stringValue = "Processes over 500 MB (\(ordered.count) · \(MemoryFormatting.bytes(totalBytes)))"
    }

    private func rebuildProcessRows() {
        processRows.removeAll(keepingCapacity: true)
        let ordered = displayedProcesses
        pageIndex = min(pageIndex, max(0, (ordered.count - 1) / pageSize))
        let start = min(pageIndex * pageSize, ordered.count)
        let end = min(start + pageSize, ordered.count)
        let visible = ordered[start..<end]
        previousPage.isEnabled = pageIndex > 0
        nextPage.isEnabled = end < ordered.count
        pageField.stringValue = ordered.isEmpty ? "No idle cleanup candidates" : "\(start + 1)–\(end) of \(ordered.count) items"
        processRows = Array(visible)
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
            let stopIdleWidth: CGFloat = 170
            agentHeading.frame = NSRect(x: 20, y: 0, width: PopoverLayout.contentWidth - stopIdleWidth - 8, height: 26)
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
        case .highMemory:
            highMemoryHeading.isHidden = false
            highMemoryHeading.frame = NSRect(x: 20, y: 0, width: PopoverLayout.contentWidth, height: 26)
            highMemoryScroll.isHidden = highMemoryRows.isEmpty
            highMemoryScroll.frame = NSRect(x: 20, y: 30, width: PopoverLayout.contentWidth,
                                           height: max(0, bodyHeight - 60))
            if highMemoryRows.isEmpty {
                showEmptyState("No processes using over 500 MB")
            } else {
                layoutPaging(previous: highMemoryPreviousPage, next: highMemoryNextPage,
                             field: highMemoryPageField, y: bodyHeight - 24)
            }
        case .cleanup:
            processHeading.isHidden = false
            processHeading.frame = NSRect(x: 20, y: 0, width: PopoverLayout.contentWidth, height: 26)
            scroll.isHidden = processRows.isEmpty
            scroll.frame = NSRect(x: 20, y: 30, width: PopoverLayout.contentWidth,
                                  height: max(0, bodyHeight - 60))
            if processRows.isEmpty {
                showEmptyState("No idle cleanup candidates")
            } else {
                layoutPaging(previous: previousPage, next: nextPage, field: pageField, y: bodyHeight - 24)
            }
        }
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
        if let processID, let index = displayedProcesses.firstIndex(where: { $0.id == processID }) {
            pageIndex = index / pageSize
        }
        selectedSection = .cleanup
        update()
        if let processID, let row = processRows.firstIndex(where: { $0.id == processID }) {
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
                  highMemoryHeading.isHidden == (section != .highMemory),
                  processHeading.isHidden == (section != .cleanup) else { return false }
            let activeScroll: NSScrollView?
            switch section {
            case .memory: activeScroll = nil
            case .chats: activeScroll = agentRows.isEmpty ? nil : agentScroll
            case .highMemory: activeScroll = highMemoryRows.isEmpty ? nil : highMemoryScroll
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
        for processTable in [table, highMemoryTable] {
            for row in 0..<processTable.numberOfRows {
                (processTable.view(atColumn: 0, row: row, makeIfNecessary: false) as? AppRowView)?.quitSpinner.stopAnimation(nil)
            }
        }
    }

    /// Explicit diagnostic opt-in: exercise the same button action as a user click.
    /// Ordinary smoke tests use sendStop: false and never send a stop request.
    func exerciseDevelopmentStop(pid: Int32, sendStop: Bool = true) -> ProcessSample? {
        guard let entry = displayedProcesses.first(where: { $0.id == pid }),
              entry.canManuallyStopGradle || entry.canManuallyStopEmulator || entry.canManuallyStopLocalhost,
              let index = displayedProcesses.firstIndex(where: { $0.id == pid }) else { return nil }
        pageIndex = index / pageSize
        selectedSection = .cleanup
        update()
        guard let row = processRows.firstIndex(where: { $0.id == pid }),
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

    @objc private func showPreviousHighMemoryPage() {
        highMemoryPageIndex = max(0, highMemoryPageIndex - 1)
        update()
        if highMemoryTable.numberOfRows > 0 { highMemoryTable.scrollRowToVisible(0) }
    }

    @objc private func showNextHighMemoryPage() {
        guard highMemoryNextPage.isEnabled else { return }
        highMemoryPageIndex += 1
        update()
        if highMemoryTable.numberOfRows > 0 { highMemoryTable.scrollRowToVisible(0) }
    }

    /// Exercise filtered process paging and ranking during the CLI smoke check, without signaling a process.
    func validateNavigation() -> Bool {
        _ = view
        let originalPage = pageIndex
        let originalHighMemoryPage = highMemoryPageIndex
        let originalSection = selectedSection
        defer {
            pageIndex = originalPage
            highMemoryPageIndex = originalHighMemoryPage
            selectedSection = originalSection
            update()
        }
        pageIndex = 0
        highMemoryPageIndex = 0
        selectedSection = .highMemory
        update()
        var highMemoryRemaining = monitor.highMemoryProcesses.map(\.id)
        repeat {
            guard highMemoryTable.numberOfRows == highMemoryRows.count,
                  highMemoryRows.count <= highMemoryPageSize,
                  !highMemoryHeading.isHidden,
                  highMemoryScroll.isHidden == highMemoryRows.isEmpty,
                  highMemoryRows.allSatisfy({ $0.memoryBytes > ProcessInventory.highMemoryThresholdBytes &&
                      monitor.processOrigins[ProcessIdentity($0.sample)] != nil }) else { return false }
            for entry in highMemoryRows {
                guard highMemoryRemaining.first == entry.id else { return false }
                highMemoryRemaining.removeFirst()
            }
            guard highMemoryNextPage.isEnabled else { break }
            guard highMemoryRows.count == highMemoryPageSize else { return false }
            let previousIndex = highMemoryPageIndex
            showNextHighMemoryPage()
            guard highMemoryPageIndex == previousIndex + 1, pageIndex == 0 else { return false }
        } while true
        guard highMemoryRemaining.isEmpty else { return false }
        while highMemoryPreviousPage.isEnabled {
            let previousIndex = highMemoryPageIndex
            showPreviousHighMemoryPage()
            guard highMemoryPageIndex == previousIndex - 1, pageIndex == 0 else { return false }
        }
        guard highMemoryPageIndex == 0 else { return false }
        selectedSection = .cleanup
        update()
        var ranked = displayedProcesses.map(\.id)
        repeat {
            guard table.numberOfRows == processRows.count else { return false }
            for entry in processRows {
                guard ranked.first == entry.id else { return false }
                if let device = monitor.simulator(for: entry) {
                    guard let row = processRows.firstIndex(where: { $0.id == entry.id }),
                          let cell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? AppRowView,
                          cell.quitButton.title == "Shut down", !cell.quitButton.isHidden,
                          cell.quitButton.isEnabled, cell.quitButton.menu == nil,
                          cell.quitButton.simulator?.id == device.id,
                          cell.quitButton.acceptsFirstMouse(for: nil),
                          cell.memoryField.stringValue == MemoryFormatting.bytes(device.memoryBytes) else { return false }
                    cell.quitButton.onTrackingChange?(true)
                    update()
                    let sameCell = table.view(atColumn: 0, row: row, makeIfNecessary: true) as? AppRowView
                    cell.quitButton.onTrackingChange?(false)
                    guard sameCell === cell else { return false }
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
        if tableView === agentTable { return agentRows.count }
        return tableView === highMemoryTable ? highMemoryRows.count : processRows.count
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
        idleChatStopTargets = hosts.flatMap { host in
            host.stoppableIdleChats(minimumIdleSeconds: Self.idleChatStopMinimumSeconds, now: now)
                .map { AgentChatRow(host: host, chat: $0) }
        }.filter { !stoppingChats.contains($0.key) }
        let count = idleChatStopTargets.count
        stopIdleChatsButton.title = count > 0 ? "Stop idle 10m+ (\(count))" : "Stop idle 10m+"
        stopIdleChatsButton.isEnabled = count > 0
        stopIdleChatsButton.toolTip = count > 0
            ? "Stop \(count) chat\(count == 1 ? "" : "s") finished and inactive for 10+ minutes."
            : "No stoppable chats have been finished and inactive for 10+ minutes."
    }

    @objc private func stopIdleAgentChats() {
        let targets = idleChatStopTargets
        guard !targets.isEmpty else { return }
        let rows = targets.filter { stoppingChats.insert($0.key).inserted }
        guard !rows.isEmpty else { return }
        lastAgentStopResult = nil
        agentStatus.stringValue = "Stopping \(rows.count) idle chat\(rows.count == 1 ? "" : "s")…"
        agentStatus.textColor = .secondaryLabelColor
        update()
        Task {
            let results = await Task.detached(priority: .userInitiated) {
                rows.compactMap { row in row.chat.map { AgentChatStopper.stop(host: row.host, chat: $0) } }
            }.value
            rows.forEach { stoppingChats.remove($0.key) }
            let stopped = results.filter(\.ok).count
            let failure = results.first { !$0.ok }?.message
            let message = failure.map { "Stopped \(stopped) of \(rows.count) idle chats. \($0)" }
                ?? "Stopped \(stopped) idle chat\(stopped == 1 ? "" : "s")."
            let result = AgentChatStopper.Result(ok: failure == nil, message: message)
            lastAgentStopResult = result
            agentStatus.stringValue = message
            agentStatus.toolTip = message
            agentStatus.textColor = result.ok ? .secondaryLabelColor : .systemRed
            update()
            monitor.refresh()
        }
    }

    @objc private func stopAgentChat(_ sender: AgentStopButton) {
        guard let row = sender.row, let chat = row.chat, row.host.activity.canStop(chat),
              stoppingChats.insert(row.key).inserted else { return }
        lastAgentStopResult = nil
        agentStatus.stringValue = "Stopping \(row.host.activity.provider == .codex ? "Codex" : "Claude") chat…"
        update()
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                AgentChatStopper.stop(host: row.host, chat: chat)
            }.value
            stoppingChats.remove(row.key)
            lastAgentStopResult = result
            agentStatus.stringValue = result.message
            agentStatus.toolTip = result.message
            agentStatus.textColor = result.ok ? .secondaryLabelColor : .systemRed
            update()
            monitor.refresh()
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
        if let agent = entry.agentActivity, !entry.canManuallyStopEmulator { labels.append(agent.label) }
        if activity != nil,
           let opportunity = monitor.assistant.opportunities.first(where: { $0.id == entry.id }),
           let permission = monitor.assistant.grants[opportunity.identity] {
            labels.append(permission ? "Auto+force" : "Auto")
        }
        return labels.joined(separator: " · ")
    }

    private func rowHeight(for entry: ProcessEntry, showsOrigin: Bool = false) -> CGFloat {
        if !showsOrigin, monitor.simulator(for: entry) != nil { return AppRowView.idleRowHeight }
        let activity = activityText(for: entry)
        if showsOrigin {
            let origin = monitor.processOrigins[ProcessIdentity(entry.sample)] ?? .unavailable
            let detail = activity.isEmpty ? origin.message : "\(origin.message) · \(activity)"
            // Allow for the list's native scroller and cell padding when measuring wrapping.
            return AppRowView.singleRowHeight + 4 + wrappedDetailHeight(detail, width: PopoverLayout.contentWidth - 20)
        }
        return activity.isEmpty ? AppRowView.singleRowHeight : AppRowView.idleRowHeight
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        if tableView === agentTable { return AgentRowView.rowHeight }
        let rows = tableView === highMemoryTable ? highMemoryRows : processRows
        guard rows.indices.contains(row) else { return AppRowView.singleRowHeight }
        return rowHeight(for: rows[row], showsOrigin: tableView === highMemoryTable)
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
            cell.activityField.stringValue = (entry.chat?.state.label ?? (entry.host.activity.connected ? "Host still running" : "Chat state unknown")) +
                (idle.map { " · inactive ~\(Int($0 / 60))m" } ?? "")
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
            cell.stopButton.isEnabled = !stoppingChats.contains(entry.key) && entry.chat.map { entry.host.activity.canStop($0) } == true
            cell.stopButton.toolTip = cell.stopButton.isEnabled ?
                (entry.host.activity.provider == .codex ? "Stop this chat's turn and background terminals, then detach it. Codex may retain memory until it unloads the thread." : "Stop this chat's Claude worker, including any ongoing work.") :
                "Individual Stop is unavailable. Enable the updated AI chat bridge and reopen the chat; unknown activity or missing turn information cannot be targeted."
            return cell
        }
        let rows = tableView === highMemoryTable ? highMemoryRows : processRows
        guard rows.indices.contains(row) else { return nil }
        let entry = rows[row]
        if tableView === table, let device = monitor.simulator(for: entry) {
            return simulatorCell(device, in: tableView)
        }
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
        cell.originField.isHidden = tableView !== highMemoryTable
        cell.originField.stringValue = tableView === highMemoryTable ? origin.message : ""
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
        cell.activityField.isHidden = cell.activityField.stringValue.isEmpty || tableView === highMemoryTable
        if entry.agentActivity?.connected == true,
           entry.agentActivity?.chats.contains(where: { $0.state == .working }) == true {
            cell.activityField.textColor = .systemYellow
        } else {
            cell.activityField.textColor = entry.canManuallyStopLocalhost || entry.developmentActivity?.blocksCleanup == false ? .secondaryLabelColor : .systemRed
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
        if tableView === highMemoryTable {
            let detail = NSMutableAttributedString(string: origin.message, attributes: [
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
        }
        cell.setQuitting(monitor.isQuitting(entry.sample), name: entry.title)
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
        cell.activityField.stringValue = "\(device.runtime) · Booted · manual shutdown"
        cell.activityField.textColor = .secondaryLabelColor
        cell.activityField.isHidden = false
        cell.activityField.toolTip = "Shutdown ends apps and tests running inside this simulator."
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
        quitSpinner.style = .spinning
        quitSpinner.controlSize = .small
        quitSpinner.isIndeterminate = true
        quitSpinner.isDisplayedWhenStopped = false
        quitSpinner.isHidden = true
        [nameField, detailField, activityField, originField, memoryField, quitButton, quitSpinner].forEach(addSubview)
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
        let buttonWidth: CGFloat = quitButton.title == "Stop emulator" ? 94 : (["Stop Gradle", "Stop server", "Shut down"].contains(quitButton.title) ? 84 : 52)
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
        activityField.frame = NSRect(x: 0, y: 4, width: max(0, memoryRight), height: 14)
        memoryField.frame = NSRect(x: memoryRight - 74, y: titleY, width: 74, height: 18)
        quitButton.frame = NSRect(x: right - buttonWidth - 4, y: titleY - 3, width: buttonWidth, height: 24)
        quitSpinner.frame = NSRect(x: right - 38, y: titleY + 1, width: 16, height: 16)
        originField.frame = NSRect(x: 0, y: 4, width: max(0, right - 4),
                                   height: max(0, bounds.height - Self.singleRowHeight - 4))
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
