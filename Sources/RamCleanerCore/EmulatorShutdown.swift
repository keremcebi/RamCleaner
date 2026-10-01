import Foundation
import Darwin

struct EmulatorShutdown {
    let executable: URL
    let serial: String
    let deviceName: String

    static func make(from inspection: ProcessInspection) -> EmulatorShutdown? {
        guard let activity = DevelopmentProcessBridge.activity(from: inspection),
              activity.kind == .headlessAndroidEmulator, let device = activity.deviceName,
              !inspection.process.sample.portsTruncated else { return nil }
        let ports = Set(inspection.process.sample.listeningPorts)
        // Only this PID's console/ADB port pair may be targeted. Never use adb -e.
        let consoles = ports.filter { $0 >= 5554 && $0 <= 5682 && $0 % 2 == 0 && ports.contains($0 + 1) }
        guard consoles.count == 1, let console = consoles.first else { return nil }
        var sdk = URL(fileURLWithPath: inspection.process.sample.path)
        for _ in 0..<4 { sdk.deleteLastPathComponent() }
        return .init(executable: sdk.appendingPathComponent("platform-tools/adb"),
                     serial: "emulator-\(console)", deviceName: device)
    }

    static func matchesDevice(_ output: String, expected: String) -> Bool {
        let lines = output.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
        return lines == [expected, "OK"]
    }

    /// Called off the main thread. SDK tools receive structured arguments, never shell text.
    func requestStop(_ sample: ProcessSample) -> Int32 {
        guard FileManager.default.isExecutableFile(atPath: executable.path) else { return ENOENT }
        let name = BoundedCommand.run(executable: executable,
                                      arguments: ["-s", serial, "emu", "avd", "name"])
        guard name.status == 0 else { return name.status }
        guard Self.matchesDevice(name.output, expected: deviceName),
              let fresh = try? ProcessInspection.read(sample),
              let current = Self.make(from: fresh), current.serial == serial,
              current.deviceName == deviceName, current.executable == executable else { return EBUSY }
        // Android's console kill command asks this particular virtual device to shut down.
        return BoundedCommand.run(executable: executable,
                                  arguments: ["-s", serial, "emu", "kill"]).status
    }
}

enum BoundedCommand {
    static func run(executable: URL, arguments: [String], timeout: TimeInterval = 5) -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        // A file avoids pipe deadlocks, including when a tool spawns a background child.
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("ramcleaner-tool-\(UUID().uuidString)")
        guard FileManager.default.createFile(atPath: url.path, contents: nil,
            attributes: [.posixPermissions: 0o600]), let output = try? FileHandle(forUpdating: url) else { return (EIO, "") }
        defer { try? output.close(); try? FileManager.default.removeItem(at: url) }
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        let finished = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in finished.signal() }
        do { try process.run() } catch { return (EIO, "") }
        guard finished.wait(timeout: .now() + timeout) == .success else {
            if process.isRunning { process.terminate() }
            if finished.wait(timeout: .now() + 0.5) == .timedOut, process.isRunning {
                _ = kill(process.processIdentifier, SIGKILL) // Only the tool we just launched.
            }
            return (ETIMEDOUT, "")
        }
        try? output.seek(toOffset: 0)
        let data = (try? output.read(upToCount: 16_384)) ?? Data()
        return (process.terminationStatus == 0 ? 0 : EIO, String(decoding: data, as: UTF8.self))
    }
}
