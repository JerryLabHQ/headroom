// swift-tools-version:5.10
import Foundation
import PackageDescription

let driver = ProcessInfo.processInfo.environment["HEADROOM_DRIVER"] == "1"

let package = Package(
    name: "Headroom",
    platforms: [.macOS(.v14)],
    targets: [
        // Directory listing and open-file lookups, straight on the macOS system calls.
        .target(name: "CDisk"),
        // Scanning, rules, safety checks and cleaning. No interface code.
        .target(name: "HeadroomCore", dependencies: ["CDisk"]),
        // The Mac app.
        // Setting HEADROOM_DRIVER=1 when building adds a way to click through the app from a script, for
        // checking the interface. Normal builds don't contain it.
        .executableTarget(name: "Headroom", dependencies: ["HeadroomCore"],
                          swiftSettings: driver ? [.define("DRIVER")] : []),
        // Read-only command line scan, used to compare the app's numbers with du.
        .executableTarget(name: "headroom-scan", dependencies: ["HeadroomCore"], path: "Sources/HeadroomScan"),
        // Tests. A plain executable because the Command Line Tools don't include XCTest.
        .executableTarget(name: "HeadroomTests", dependencies: ["HeadroomCore", "CDisk"], path: "Tests"),
    ]
)
