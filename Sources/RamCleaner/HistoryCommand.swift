import Foundation
import RamCleanerCore

/// These commands never start the app, take a live sample, or change cleanup permissions.
func runHistoryCommand() -> Never {
    let arguments = CommandLine.arguments
    let exportIndex = arguments.firstIndex(of: "--history-export")
    let databaseIndex = arguments.firstIndex(of: "--history-db")
    if let index = exportIndex, !arguments.indices.contains(index + 1) {
        fputs("Usage: RamCleaner --history-export /path/to/history.jsonl\n", stderr)
        exit(1)
    }
    if let index = databaseIndex, !arguments.indices.contains(index + 1) {
        fputs("--history-db requires a database path.\n", stderr)
        exit(1)
    }
    let database = databaseIndex.map { URL(fileURLWithPath: arguments[$0 + 1]) } ?? HistoryStore.databaseURL
    let destination = exportIndex.map { URL(fileURLWithPath: arguments[$0 + 1]) }
    Task.detached {
        do {
            let store = HistoryStore(url: database)
            if let destination {
                try await store.export(to: destination)
                print("History exported to \(destination.path)")
            } else {
                let summary = try await store.summary()
                let encoder = JSONEncoder()
                encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                encoder.dateEncodingStrategy = .iso8601
                let data = try encoder.encode(summary)
                print(String(decoding: data, as: UTF8.self))
            }
            exit(0)
        } catch {
            fputs("Historical data: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
    dispatchMain()
}
