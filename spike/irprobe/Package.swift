// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "irprobe",
    platforms: [.macOS(.v13)],
    targets: [.executableTarget(name: "irprobe", linkerSettings: [.linkedFramework("IOUSBHost"), .linkedFramework("IOKit")])]
)
