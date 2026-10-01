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
}
