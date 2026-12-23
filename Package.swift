// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "RamCleaner",
    platforms: [.macOS(.v13)],
    products: [.executable(name: "RamCleaner", targets: ["RamCleaner"])],
    targets: [
        .systemLibrary(name: "CSQLite"),
        .target(name: "CMemory", linkerSettings: [
            .linkedLibrary("proc"), .linkedFramework("IOKit"), .linkedFramework("CoreFoundation"),
        ]),
        .target(name: "RamCleanerCore", dependencies: ["CMemory", "CSQLite"]),
        .executableTarget(name: "RamCleaner", dependencies: ["RamCleanerCore"]),
        .testTarget(name: "RamCleanerCoreTests", dependencies: ["RamCleanerCore"]),
    ]
)
