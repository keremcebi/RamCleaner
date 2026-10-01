import AppKit

@MainActor
enum AgentBridgeInstaller {
    struct Result: Sendable {
        let succeeded: Bool
        let message: String
    }

    static var automaticallyEnabled: Bool {
        get {
            UserDefaults.standard.object(forKey: "aiChatBridgeEnabled") == nil ||
                UserDefaults.standard.bool(forKey: "aiChatBridgeEnabled")
        }
        set { UserDefaults.standard.set(newValue, forKey: "aiChatBridgeEnabled") }
    }

    private static var isRunning = false

    static func run(disable: Bool) async -> Result {
        guard !isRunning else {
            return Result(succeeded: false, message: "AI chat bridge setup is already running. Try again shortly.")
        }
        guard let script = Bundle.main.url(forResource: "install", withExtension: "py", subdirectory: "Agents") else {
            return Result(succeeded: false, message: "AI chat bridge installer is missing. Build the app bundle first.")
        }
        isRunning = true
        defer { isRunning = false }
        return await Task.detached(priority: .utility) {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [script.path, disable ? "--disable" : "--enable"]
            let output = Pipe()
            process.standardOutput = output
            process.standardError = output
            do {
                try process.run()
                let data = output.fileHandleForReading.readDataToEndOfFile()
                process.waitUntilExit()
                return Result(succeeded: process.terminationStatus == 0,
                              message: String(decoding: data, as: UTF8.self))
            } catch {
                return Result(succeeded: false, message: "Could not configure the AI chat bridge: \(error.localizedDescription)")
            }
        }.value
    }
}

extension PopoverController {
    @objc func enableAgentBridge() { runAgentBridgeInstaller(disable: false) }
    @objc func disableAgentBridge() { runAgentBridgeInstaller(disable: true) }

    private func runAgentBridgeInstaller(disable: Bool) {
        Task {
            let result = await AgentBridgeInstaller.run(disable: disable)
            if result.succeeded { AgentBridgeInstaller.automaticallyEnabled = !disable }
            showAgentBridgeResult(result.message)
        }
    }

    private func showAgentBridgeResult(_ message: String) {
        let alert = NSAlert()
        alert.messageText = "AI chat bridge"
        alert.informativeText = message
        alert.addButton(withTitle: "Done")
        alert.runModal()
    }
}
