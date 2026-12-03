// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FestappLive",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "FestappLiveCore"),
        .executableTarget(name: "FestappLive", dependencies: ["FestappLiveCore"]),
        .testTarget(name: "FestappLiveTests", dependencies: ["FestappLiveCore", "FestappLive"]),
    ]
)
