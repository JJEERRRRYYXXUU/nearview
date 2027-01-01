// swift-tools-version: 5.10
import Foundation
import PackageDescription

// A fresh checkout can still run the legacy protocol and codec tests. Run
// Scripts/build-apple-core.sh before opening the native P2P app project.
let binary = ".build/apple/NearviewCoreFFI.xcframework"
let native = FileManager.default.fileExists(
    atPath: URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent(binary).path)
// Make the dependency graph authoritative even if DerivedData still holds a
// module from a previous build with the framework present.
let nativeSettings: [SwiftSetting] = native ? [.define("NEARVIEW_NATIVE_PEER")] : []
let bridge: [Target] = native ? [
    .binaryTarget(name: "NearviewCoreFFI", path: binary),
    .target(
        name: "NearviewCore", dependencies: ["NearviewCoreFFI"], path: ".build/apple/Swift",
        linkerSettings: [
            .linkedFramework("Network"), .linkedFramework("Security"), .linkedFramework("SystemConfiguration"),
            .linkedLibrary("resolv"),
        ]),
] : []

let modules = ["SharedProtocol", "MediaCore", "TransportCore", "InputCore", "HostCore", "ClientCore"]
let package = Package(
    name: "Nearview",
    platforms: [.macOS(.v14), .iOS("17.4")],
    products: modules.map { .library(name: $0, targets: [$0]) } + [
        .library(name: "NativePeer", targets: ["NativePeer"]),
        .executable(name: "nearview-lab", targets: ["NearviewLab"]),
        .executable(name: "NearviewHost", targets: ["NearviewHost"]),
        .executable(name: "NearviewMac", targets: ["NearviewMac"]),
    ],
    targets: bridge + [
        .target(
            name: "NativePeer",
            dependencies: ["TransportCore", "SharedProtocol"] + (native ? ["NearviewCore"] : []),
            swiftSettings: nativeSettings),
        .target(name: "SharedProtocol"),
        .target(name: "MediaCore", dependencies: ["SharedProtocol"]),
        .target(name: "TransportCore", dependencies: ["SharedProtocol"]),
        .target(name: "InputCore", dependencies: ["SharedProtocol"] + (native ? ["NearviewCore"] : []),
                swiftSettings: nativeSettings),
        .target(name: "HostCore", dependencies: ["SharedProtocol", "MediaCore", "TransportCore", "InputCore"]),
        .target(name: "ClientCore", dependencies: ["SharedProtocol", "MediaCore", "TransportCore", "InputCore"]),
        .target(name: "Verification", dependencies: modules.map { .target(name: $0) }),
        .executableTarget(
            name: "NearviewLab",
            dependencies: ["Verification", "MediaCore", "HostCore", "ClientCore", "TransportCore", "SharedProtocol"]),
        .executableTarget(
            name: "NearviewHost", dependencies: modules.map { .target(name: $0) } + ["NativePeer"], path: "Apps/Host",
            exclude: ["Info.plist"]),
        .executableTarget(
            name: "NearviewMac",
            dependencies: ["ClientCore", "SharedProtocol", "TransportCore", "MediaCore", "InputCore", "NativePeer"],
            path: "Apps/MacViewer", exclude: ["Info.plist"]),
        .testTarget(
            name: "NearviewTests",
            dependencies: ["Verification", "NativePeer"] + (native ? ["NearviewCore"] : []),
            swiftSettings: nativeSettings),
    ],
    swiftLanguageVersions: [.v5]
)
