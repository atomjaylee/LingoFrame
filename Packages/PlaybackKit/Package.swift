// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "PlaybackKit",
    platforms: [.macOS(.v15)],
    products: [.library(name: "PlaybackKit", targets: ["PlaybackKit"])],
    dependencies: [
        .package(path: "../LearningCore"),
        .package(path: "../PlaybackCore"),
        .package(url: "https://github.com/superuser404notfound/AetherEngine.git", exact: "7.85.0"),
        // Tools/Subtitles/build.sh 构建 SwiftLibass 1.5.0 和重编译的双架构字幕库。
        .package(path: "../../build/swift-libass"),
    ],
    targets: [
        .target(name: "PlaybackNative", dependencies: [
            "LearningCore",
            "PlaybackCore",
            .product(name: "AetherEngine", package: "AetherEngine"),
            .product(name: "SwiftLibass", package: "swift-libass"),
        ], path: "Sources/PlaybackNative", resources: [.copy("Resources/SubtitleRenderingNotices.txt")]),
        .target(name: "PlaybackKit", dependencies: ["PlaybackCore", "PlaybackNative"],
                path: "Sources/PlaybackKitFacade"),
        .testTarget(name: "PlaybackKitTests", dependencies: [
            "PlaybackKit", "PlaybackNative",
            .product(name: "SwiftLibass", package: "swift-libass"),
        ]),
    ]
)
