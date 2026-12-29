// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Headroom",
    platforms: [.macOS(.v14)],
    targets: [
        // Directory listing and open-file lookups, straight on the macOS system calls.
        .target(name: "CDisk"),
        // Scanning, rules, safety checks and cleaning. No interface code.
        .target(name: "HeadroomCore", dependencies: ["CDisk"]),
        // The Mac app.
        .executableTarget(name: "Headroom", dependencies: ["HeadroomCore"]),
        // Read-only command line scan, used to compare the app's numbers with du.
        .executableTarget(name: "headroom-scan", dependencies: ["HeadroomCore"], path: "Sources/HeadroomScan"),
        // Tests. A plain executable because the Command Line Tools don't include XCTest.
        .executableTarget(name: "HeadroomTests", dependencies: ["HeadroomCore"], path: "Tests"),
    ]
)
