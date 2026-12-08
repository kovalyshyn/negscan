// swift-tools-version:5.9
// THROWAWAY SPIKE: checks what the Epson ICA driver exposes for the V600.
import PackageDescription

let package = Package(
    name: "probe",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "probe", path: "Sources/probe")
    ]
)
