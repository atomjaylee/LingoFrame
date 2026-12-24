// swift-tools-version: 6.2
import PackageDescription

// 直接编译应用使用的会话代码，不启动资源库，也不读取本机账户。
let package = Package(
    name: "PlaybackSessionTests",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../Packages/LearningCore"),
        .package(path: "../Packages/MediaServerKit"),
        .package(path: "../Packages/PlaybackKit"),
    ],
    targets: [
        .testTarget(name: "PlaybackSessionTests", dependencies: ["LearningCore", "MediaServerKit", "PlaybackKit"],
                    path: ".", exclude: [
                        "Resources", "Info.plist", "ELEnglish.entitlements",
                        "Sources/App", "Sources/Home", "Sources/Library", "Sources/Settings",
                        "Sources/Player/PlayerCommands.swift", "Sources/Player/PlayerLearning.swift",
                        "Sources/Player/PlayerPanels.swift", "Sources/Player/PlayerWindow.swift",
                    ], sources: ["Sources/Player/PlaybackSession.swift", "Sources/Player/ReviewClip.swift", "Tests"]),
    ]
)
