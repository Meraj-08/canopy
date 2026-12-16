// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Canopy",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CanopyEngine"),
        .testTarget(name: "CanopyEngineTests", dependencies: ["CanopyEngine"]),
        .target(name: "CanopyBrowser"),
        .testTarget(name: "CanopyBrowserTests", dependencies: ["CanopyBrowser"]),
        .target(name: "CanopyDesktop"),
        .testTarget(name: "CanopyDesktopTests", dependencies: ["CanopyDesktop"]),
        .target(name: "CanopyCamera"),
        .testTarget(name: "CanopyCameraTests", dependencies: ["CanopyCamera"]),
        .target(name: "CanopySpeech"),
        .testTarget(name: "CanopySpeechTests", dependencies: ["CanopySpeech"]),
        .target(name: "CanopyPoster"),
        .testTarget(name: "CanopyPosterTests", dependencies: ["CanopyPoster"]),
        .target(name: "CanopyCore"),
        .target(name: "CanopyCursor"),
        .target(name: "CanopyAX", dependencies: ["CanopyCore"]),
        .executableTarget(name: "FieldNotes"),
        .executableTarget(name: "Canopy", dependencies: ["CanopyEngine", "CanopyCore", "CanopyCursor", "CanopyAX", "CanopyPoster", "CanopySpeech", "CanopyCamera", "CanopyDesktop", "CanopyBrowser"]),
        .testTarget(name: "CanopyCoreTests", dependencies: ["CanopyCore"]),
        .testTarget(name: "CanopyCursorTests", dependencies: ["CanopyCursor"])
    ]
)
