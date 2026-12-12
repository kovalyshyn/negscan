// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "negscan",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "NegscanCore", path: "Sources/NegscanCore"),
        .executableTarget(name: "negscan", dependencies: ["NegscanCore"], path: "Sources/negscan",
                          linkerSettings: [.linkedFramework("IOUSBHost"), .linkedFramework("IOKit")]),
        .testTarget(name: "NegscanCoreTests", dependencies: ["NegscanCore"], path: "Tests/NegscanCoreTests"),
    ]
)
