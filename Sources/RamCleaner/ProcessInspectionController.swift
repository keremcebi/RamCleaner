import AppKit
import RamCleanerCore

/// Lives independently of the transient menu bar popover, and releases on close.
@MainActor
final class ProcessInspectionController: NSWindowController, NSWindowDelegate {
    private static var active: ProcessInspectionController?
    private let sample: ProcessSample
    private let textView = NSTextView()
    private let refreshButton = NSButton(title: "Refresh", target: nil, action: nil)
    private let copyButton = NSButton(title: "Copy report", target: nil, action: nil)
    private var inspectionTask: Task<Void, Never>?

    static func present(_ sample: ProcessSample) {
        active?.close()
        let controller = ProcessInspectionController(sample: sample)
        active = controller
        controller.showWindow(nil)
        NSApp.activate(ignoringOtherApps: true)
        controller.refresh()
    }

    private init(sample: ProcessSample) {
        self.sample = sample
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 700, height: 560),
                              styleMask: [.titled, .closable, .miniaturizable, .resizable], backing: .buffered, defer: false)
        window.title = "Inspect \(sample.name) · PID \(sample.pid)"
        window.minSize = NSSize(width: 460, height: 300)
        window.isReleasedWhenClosed = false
        super.init(window: window)
        window.delegate = self
        window.center()
        let content = window.contentView!
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        textView.isEditable = false
        textView.isSelectable = true
        textView.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        textView.textContainerInset = NSSize(width: 12, height: 12)
        textView.isVerticallyResizable = true
        textView.isHorizontallyResizable = false
        textView.autoresizingMask = [.width]
        textView.textContainer?.widthTracksTextView = true
        textView.setAccessibilityLabel("Process inspection report")
        scroll.documentView = textView
        refreshButton.target = self
        refreshButton.action = #selector(refresh)
        refreshButton.bezelStyle = .rounded
        copyButton.target = self
        copyButton.action = #selector(copyReport)
        copyButton.bezelStyle = .rounded
        for view in [scroll, refreshButton, copyButton] {
            view.translatesAutoresizingMaskIntoConstraints = false
            content.addSubview(view)
        }
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            scroll.topAnchor.constraint(equalTo: content.topAnchor, constant: 16),
            scroll.bottomAnchor.constraint(equalTo: refreshButton.topAnchor, constant: -12),
            refreshButton.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 16),
            refreshButton.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            copyButton.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -16),
            copyButton.centerYAnchor.constraint(equalTo: refreshButton.centerYAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError("Programmatic UI") }

    /// Render the actual report window during diagnostics without capturing the desktop.
    static func writePreview(sample: ProcessSample, to url: URL) throws {
        let report = try ProcessInspection.read(sample)
        let controller = ProcessInspectionController(sample: sample)
        controller.textView.string = report.displayText
        let window = controller.window!
        defer { window.close() }
        window.setFrameOrigin(NSPoint(x: -10000, y: -10000))
        window.orderFront(nil)
        let view = window.contentView!
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        guard let bitmap = view.bitmapImageRepForCachingDisplay(in: view.bounds) else {
            throw CocoaError(.fileWriteUnknown)
        }
        view.cacheDisplay(in: view.bounds, to: bitmap)
        guard let png = bitmap.representation(using: .png, properties: [:]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        try png.write(to: url)
    }

    @objc private func refresh() {
        inspectionTask?.cancel()
        refreshButton.isEnabled = false
        copyButton.isEnabled = false
        textView.string = "Inspecting process…"
        let sample = sample
        inspectionTask = Task { [weak self] in
            let result = await Task.detached(priority: .utility) {
                Result { try ProcessInspection.read(sample) }
            }.value
            guard !Task.isCancelled, let self else { return }
            self.refreshButton.isEnabled = true
            switch result {
            case let .success(report):
                self.textView.string = report.displayText
                self.copyButton.isEnabled = true
            case let .failure(error): self.textView.string = error.localizedDescription
            }
            self.textView.scrollToBeginningOfDocument(nil)
        }
    }

    @objc private func copyReport() {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(textView.string, forType: .string)
    }

    func windowWillClose(_ notification: Notification) {
        inspectionTask?.cancel()
        if Self.active === self { Self.active = nil }
    }
}
