// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Canopy",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "CanopyEngine"),
        .testTarget(name: "CanopyEngineTests", dependencies: ["CanopyEngine"]),
        .target(name: "CanopyBrowser", dependencies: ["CanopyBrainClient"]),
        .testTarget(name: "CanopyBrowserTests", dependencies: ["CanopyBrowser"]),
        .target(name: "CanopyDesktop", dependencies: ["CanopyBrainClient"]),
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
        .testTarget(name: "CanopyAXTests", dependencies: ["CanopyAX", "CanopyCore"]),
        .target(name: "CanopyBrainClient"),
        .testTarget(name: "CanopyBrainClientTests", dependencies: ["CanopyBrainClient"]),
        .target(name: "CanopyOverlay"),
        .testTarget(name: "CanopyOverlayTests", dependencies: ["CanopyOverlay"]),
        .executableTarget(name: "FieldNotes"),
        .executableTarget(
            name: "Canopy",
            dependencies: [
                "CanopyEngine", "CanopyCore", "CanopyCursor", "CanopySpeech", "CanopyDesktop",
                "CanopyBrainClient", "CanopyOverlay", "CanopyBrowser"
            ]
        ),
        .testTarget(name: "CanopyTests", dependencies: ["Canopy", "CanopyDesktop"]),
        .executableTarget(
            name: "CanopySmoke",
            dependencies: [
                "CanopyEngine", "CanopyCore", "CanopyCursor",
                "CanopyPoster", "CanopyCamera", "CanopyDesktop",
                "CanopyBrowser", "CanopyBrainClient"
            ]
        ),
        .testTarget(name: "CanopyCoreTests", dependencies: ["CanopyCore"]),
        .testTarget(name: "CanopyCursorTests", dependencies: ["CanopyCursor"])
    ]
)
