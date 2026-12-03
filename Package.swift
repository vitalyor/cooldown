// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "Cooldown",
    platforms: [.macOS("26.0"), .iOS("26.0")],
    products: [
        .executable(name: "Cooldown", targets: ["Cooldown"]),
        .library(name: "CooldownLink", targets: ["CooldownLink"]),
        .executable(name: "CooldownFilter", targets: ["CooldownFilter"]),
    ],
    targets: [
        .target(name: "CooldownLink", path: "Sources/CooldownLink"),
        // What the traffic filter decides, shared by the app (settings, self-test) and its system extension.
        .target(name: "CooldownFilterCore", path: "Sources/CooldownFilterCore"),
        .executableTarget(name: "CooldownFilter", dependencies: ["CooldownFilterCore"], path: "Sources/CooldownFilter"),
        .executableTarget(name: "Cooldown", dependencies: ["CooldownLink", "CooldownFilterCore"], path: "Sources/Cooldown"),
        .testTarget(name: "CooldownLinkTests", dependencies: ["CooldownLink"], path: "Tests/CooldownLinkTests"),
        .testTarget(name: "CooldownTests", dependencies: ["Cooldown", "CooldownLink"], path: "Tests/CooldownTests"),
    ]
)
