import AppKit
import RamCleanerCore

@MainActor
enum MenuBarIcon {
    private static let normal: NSImage? = {
        let image = NSImage(systemSymbolName: "memorychip", accessibilityDescription: "RamCleaner")
        image?.isTemplate = true
        image?.size = NSSize(width: 18, height: 18)
        return image
    }()

    private static let underPressure: NSImage? = {
        guard let normal else { return nil }
        let image = NSImage(size: normal.size, flipped: false) { bounds in
            normal.draw(in: bounds)
            NSColor(srgbRed: 1, green: 0, blue: 0, alpha: 1).setFill()
            bounds.fill(using: .sourceIn)
            return true
        }
        // Preserve the icon's red pixels without overriding the button's text color.
        image.isTemplate = false
        image.accessibilityDescription = "RamCleaner — memory under pressure"
        return image
    }()

    static func image(for pressure: MemoryPressure?) -> NSImage? {
        switch pressure {
        case .warning, .critical: return underPressure ?? normal
        default: return normal
        }
    }
}
