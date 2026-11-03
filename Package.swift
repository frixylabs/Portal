// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Portal",
    platforms: [.macOS(.v15), .iOS(.v18)],
    products: [
        .library(name: "PortalKit", targets: ["PortalKit"]),
        .executable(name: "PortalHost", targets: ["PortalHost"]),
    ],
    targets: [
        .target(name: "PortalKit", swiftSettings: [.swiftLanguageMode(.v5)]),
        .executableTarget(
            name: "PortalHost",
            dependencies: ["PortalKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "PortalTests",
            dependencies: ["PortalHost", "PortalKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
