// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "AutopilotMac",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(
            name: "AutopilotMac", path: "Sources/AutopilotMac",
            // Embeds Info.plist so macOS can ask for microphone permission.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT",
                                           "-Xlinker", "__info_plist", "-Xlinker", "Info.plist"])]
        )
    ]
)
