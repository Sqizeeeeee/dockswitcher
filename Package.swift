// swift-tools-version: 6.4
import PackageDescription

let package = Package(
    name: "DockSwitcher",
    platforms: [.macOS("27.0")],
    targets: [
        .target(name: "Profiles"),
        .executableTarget(name: "DockSwitcher", dependencies: ["Profiles"]),
        .executableTarget(name: "ProfilesTests", dependencies: ["Profiles"], path: "Tests/ProfilesTests")
    ]
)
