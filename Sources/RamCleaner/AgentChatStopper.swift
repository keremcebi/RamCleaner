import Foundation
import RamCleanerCore

enum AgentChatStopper {
    struct Result: Decodable, Sendable {
        let ok: Bool
        let message: String
    }

    private struct Request: Encodable {
        let pid: Int32
        let startSeconds: UInt64
        let startMicroseconds: UInt64
        let path: String
        let controlToken: String
        let chatID: String
        let expectedState: AgentChatState
        let expectedStateSinceUptime: TimeInterval
    }

    static func stop(host: AgentHostSummary, chat: AgentChat) -> Result {
        if host.activity.canStopUnknownClaudeChat(chat) { return stopUnknownClaudeChat(host: host, chat: chat) }
        guard let activity = AgentActivityBridge.read(host.sample), activity.canStop(chat),
              let current = activity.chats.first(where: { $0.id == chat.id }),
              current.state == chat.state, current.stateSinceUptime == chat.stateSinceUptime,
              let token = activity.controlToken,
              let script = Bundle.main.url(forResource: "bridge", withExtension: "py", subdirectory: "Agents") else {
            return Result(ok: false, message: "Chat control is unavailable or its activity changed. Refresh, or enable the updated AI chat bridge and reopen the chat.")
        }
        let request = Request(pid: host.sample.pid, startSeconds: host.sample.startSeconds,
            startMicroseconds: host.sample.startMicroseconds, path: host.sample.path,
            controlToken: token, chatID: chat.id, expectedState: chat.state,
            expectedStateSinceUptime: chat.stateSinceUptime)
        do {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/python3")
            process.arguments = [script.path, "--stop"]
            let input = Pipe(), output = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = FileHandle.nullDevice
            try process.run()
            try input.fileHandleForWriting.write(contentsOf: JSONEncoder().encode(request))
            try input.fileHandleForWriting.close()
            let data = output.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return try JSONDecoder().decode(Result.self, from: data)
        } catch {
            return Result(ok: false, message: "Could not stop this chat: \(error.localizedDescription)")
        }
    }

    /// The bridge refuses chats whose state it lost, and bridges already running keep their old code.
    /// The bridge's own Claude stop ends the worker, so do the same: one worker serves one chat.
    private static func stopUnknownClaudeChat(host: AgentHostSummary, chat: AgentChat) -> Result {
        guard let activity = AgentActivityBridge.read(host.sample), activity.canStopUnknownClaudeChat(chat),
              let current = activity.chats.first, current.stateSinceUptime == chat.stateSinceUptime else {
            return Result(ok: false, message: "The chat's activity changed. Refresh before trying again.")
        }
        let status = host.sample.requestStop()
        guard status == 0 else {
            return Result(ok: false, message: status == ESRCH ? "The chat process has already exited."
                          : "Could not stop this chat (error \(status)).")
        }
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            if host.sample.terminationStatus() != 0 { return Result(ok: true, message: "Claude chat worker stopped.") }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return Result(ok: false, message: "Stop was sent, but the Claude worker has not exited yet.")
    }
}
