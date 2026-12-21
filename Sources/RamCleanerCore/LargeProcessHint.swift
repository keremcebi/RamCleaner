import Foundation

/// What the user can do themselves about a large process RamCleaner offers no action for.
/// Only helpers whose safe remedy lives in their own app get a hint; anything else gets none.
public enum LargeProcessHint {
    public static func hint(for entry: ProcessEntry) -> String? {
        hint(category: entry.category, name: "\(entry.title) \(entry.sample.name)")
    }

    public static func hint(category: ProcessCategory, name: String) -> String? {
        switch category {
        case .vscode:
            if name.contains("(Renderer)") { return "One VS Code window. Close windows you aren't using." }
            if name.contains("(Plugin)") {
                return "Runs one window's extensions. Find the heavy one in Help → Open Process Explorer, or run Developer: Restart Extension Host."
            }
            if name.contains("(GPU)") { return "Draws VS Code's windows; it shrinks as you close them." }
            return nil
        case .chrome:
            if name.contains("(Renderer)") {
                return "A Chrome tab or extension. Find it in Chrome's Window → Task Manager and close it there."
            }
            if name.contains("(GPU)") { return "Draws Chrome's pages; it shrinks as you close heavy tabs." }
            return nil
        default:
            return nil
        }
    }
}
