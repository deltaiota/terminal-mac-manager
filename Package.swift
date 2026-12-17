// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "terminal-mac-manager",
    platforms: [.macOS(.v14)],
    products: [.executable(name: "tmm", targets: ["ManagerCLI"])],
    targets: [
        .target(name: "ManagerCore", linkerSettings: [.linkedLibrary("sqlite3")]),
        .target(name: "ManagerRuntime", dependencies: ["ManagerCore"]),
        .target(name: "ManagerMCP", dependencies: ["ManagerCore"]),
        .executableTarget(name: "ManagerCLI", dependencies: ["ManagerCore", "ManagerRuntime", "ManagerMCP"]),
        .testTarget(name: "ManagerCoreTests", dependencies: ["ManagerCore"]),
        .testTarget(name: "ManagerRuntimeTests", dependencies: ["ManagerRuntime", "ManagerCore"]),
        .testTarget(name: "ManagerMCPTests", dependencies: ["ManagerMCP", "ManagerCore"]),
    ]
)
