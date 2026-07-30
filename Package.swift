// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "OVPNClient",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "OVPNShared"),
        .executableTarget(
            name: "OVPNClient",
            dependencies: ["OVPNShared"]
        ),
        .executableTarget(
            name: "ovpnhelper",
            dependencies: ["OVPNShared"]
        ),
    ]
)
