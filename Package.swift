// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "KioskHost",
    platforms: [
        .iOS(.v16),
        .macOS(.v13),
    ],
    products: [
        .library(
            name: "KioskCore",
            targets: ["KioskCore"]
        ),
        .library(
            name: "KioskAuth",
            targets: ["KioskAuth"]
        ),
        .library(
            name: "KioskTimeclock",
            targets: ["KioskTimeclock"]
        ),
        .library(
            name: "KioskNetworking",
            targets: ["KioskNetworking"]
        ),
        .library(
            name: "KioskLifecycle",
            targets: ["KioskLifecycle"]
        ),
        .library(
            name: "KioskVerification",
            targets: ["KioskVerification"]
        ),
        .library(
            name: "KioskIOS",
            targets: ["KioskIOS"]
        ),
        .library(
            name: "KioskHost",
            targets: [
                "KioskCore",
                "KioskAuth",
                "KioskTimeclock",
                "KioskNetworking",
                "KioskLifecycle",
                "KioskVerification",
                "KioskIOS",
            ]
        ),
    ],
    dependencies: [],
    targets: [
        // MARK: - Layer 1: Pure Swift Core (Linux & iOS/macOS, Zero UIKit)
        .target(
            name: "KioskCore",
            dependencies: [],
            resources: [
                .copy("Resources/PrivacyInfo.xcprivacy"),
            ]
        ),
        .target(
            name: "KioskAuth",
            dependencies: ["KioskCore"]
        ),
        .target(
            name: "KioskTimeclock",
            dependencies: ["KioskCore"]
        ),
        .target(
            name: "KioskNetworking",
            dependencies: ["KioskCore"]
        ),
        .target(
            name: "KioskLifecycle",
            dependencies: ["KioskCore"]
        ),
        .target(
            name: "KioskVerification",
            dependencies: ["KioskCore"]
        ),

        // MARK: - Layer 2: Native iOS Platform Adapters (#if os(iOS) && canImport(UIKit))
        .target(
            name: "KioskIOS",
            dependencies: [
                "KioskCore",
                "KioskAuth",
                "KioskTimeclock",
                "KioskNetworking",
                "KioskLifecycle",
                "KioskVerification",
            ]
        ),

        // MARK: - Test Targets
        .testTarget(
            name: "KioskCoreTests",
            dependencies: ["KioskCore"]
        ),
        .testTarget(
            name: "KioskAuthTests",
            dependencies: ["KioskCore", "KioskAuth"]
        ),
        .testTarget(
            name: "KioskTimeclockTests",
            dependencies: ["KioskCore", "KioskTimeclock"]
        ),
        .testTarget(
            name: "KioskNetworkingTests",
            dependencies: ["KioskCore", "KioskNetworking"]
        ),
        .testTarget(
            name: "KioskLifecycleTests",
            dependencies: ["KioskCore", "KioskLifecycle"]
        ),
        .testTarget(
            name: "KioskVerificationTests",
            dependencies: ["KioskCore", "KioskVerification"]
        ),
        .testTarget(
            name: "KioskIOSTests",
            dependencies: [
                "KioskCore",
                "KioskAuth",
                "KioskTimeclock",
                "KioskNetworking",
                "KioskLifecycle",
                "KioskVerification",
                "KioskIOS",
            ]
        ),
        .testTarget(
            name: "KioskIntegrationTests",
            dependencies: [
                "KioskCore",
                "KioskAuth",
                "KioskTimeclock",
                "KioskNetworking",
                "KioskLifecycle",
                "KioskVerification",
                "KioskIOS",
            ]
        ),
    ]
)
