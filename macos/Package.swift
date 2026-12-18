// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "JioJoinMac",
    platforms: [
        .macOS(.v13),
    ],
    products: [
        .library(name: "JioJoinCore", targets: ["JioJoinCore"]),
        .executable(name: "JioJoinMac", targets: ["JioJoinMac"]),
    ],
    targets: [
        .target(
            name: "JioJoinCore",
            linkerSettings: [
                .linkedFramework("Network"),
                .linkedFramework("Security"),
                .linkedFramework("Contacts"),
                .linkedFramework("CoreAudio"),
            ]
        ),
        .executableTarget(
            name: "JioJoinMac",
            dependencies: ["JioJoinCore"],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("UserNotifications"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .testTarget(
            name: "JioJoinCoreTests",
            dependencies: ["JioJoinCore"]
        ),
    ]
)
