// swift-tools-version: 6.2
import PackageDescription

// 直接编译应用使用的会话和首页推荐代码，不启动资源库，也不读取本机账户。
let package = Package(
    name: "PlaybackSessionTests",
    platforms: [.macOS(.v15)],
    dependencies: [
        .package(path: "../Packages/LearningCore"),
        .package(path: "../Packages/MediaServerKit"),
        .package(path: "../Packages/PlaybackKit"),
        .package(path: "../Packages/TMDBKit"),
    ],
    targets: [
        .testTarget(name: "PlaybackSessionTests", dependencies: ["LearningCore", "MediaServerKit", "PlaybackKit", "TMDBKit"],
                    path: ".", exclude: [
                        "Resources", "Info.plist", "ELEnglish.entitlements",
                        "Sources/App", "Sources/Library", "Sources/Settings",
                        "Sources/Home/HomeView.swift", "Sources/Home/BackdropFocus.swift", "Sources/Home/HeroInfoPanel.swift",
                        "Sources/Player/PlayerCommands.swift", "Sources/Player/PlayerLearning.swift",
                        "Sources/Player/PlayerPanels.swift", "Sources/Player/PlayerWindow.swift",
                    ], sources: ["Sources/Player/PlaybackSession.swift", "Sources/Player/ReviewClip.swift",
                                 "Sources/Player/PlayerVideoInfo.swift", "Sources/Home/LearningCatalog.swift",
                                 "Sources/Home/MediaIndex.swift", "Tests"]),
    ]
)
