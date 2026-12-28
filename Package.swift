// swift-tools-version: 5.10
import PackageDescription

let modules = ["SharedProtocol", "MediaCore", "TransportCore", "InputCore", "HostCore", "ClientCore"]
let package = Package(
    name: "Nearview",
    platforms: [.macOS(.v14), .iOS("17.4")],
    products: modules.map { .library(name: $0, targets: [$0]) } + [
        .executable(name: "nearview-lab", targets: ["NearviewLab"]),
        .executable(name: "NearviewHost", targets: ["NearviewHost"]),
        .executable(name: "NearviewMac", targets: ["NearviewMac"]),
    ],
    targets: [
        .target(name: "SharedProtocol"),
        .target(name: "MediaCore", dependencies: ["SharedProtocol"]),
        .target(name: "TransportCore", dependencies: ["SharedProtocol"]),
        .target(name: "InputCore", dependencies: ["SharedProtocol"]),
        .target(name: "HostCore", dependencies: ["SharedProtocol", "MediaCore", "TransportCore", "InputCore"]),
        .target(name: "ClientCore", dependencies: ["SharedProtocol", "MediaCore", "TransportCore", "InputCore"]),
        .target(name: "Verification", dependencies: modules.map { .target(name: $0) }),
        .executableTarget(
            name: "NearviewLab",
            dependencies: ["Verification", "MediaCore", "HostCore", "ClientCore", "TransportCore", "SharedProtocol"]),
        .executableTarget(
            name: "NearviewHost", dependencies: modules.map { .target(name: $0) }, path: "Apps/Host",
            exclude: ["Info.plist"]),
        .executableTarget(
            name: "NearviewMac",
            dependencies: ["ClientCore", "SharedProtocol", "TransportCore", "MediaCore", "InputCore"],
            path: "Apps/MacViewer"),
        .testTarget(name: "NearviewTests", dependencies: ["Verification"]),
    ],
    swiftLanguageVersions: [.v5]
)
