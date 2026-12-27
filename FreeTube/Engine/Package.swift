// swift-tools-version: 6.0
//
// FreeTube's media engine: Python 3.13 + yt-dlp, and FFmpeg 9.1.
// The two frameworks are not in git. Run `Engine/scripts/bootstrap.sh` once before opening Xcode.
import PackageDescription

let package = Package(
    name: "Engine",
    platforms: [.iOS(.v17)],
    products: [
        .library(name: "FreeTubeEngine", type: .static, targets: ["FreeTubeEngine"]),
        .library(name: "FFmpegSupport", type: .static, targets: ["FFmpegSupport"]),
    ],
    targets: [
        .binaryTarget(name: "Python", path: "Frameworks/Python.xcframework"),
        .binaryTarget(name: "FFmpeg", path: "Frameworks/FFmpeg.xcframework"),
        .target(name: "CFreeTubePython", dependencies: ["Python"]),
        .target(name: "FreeTubeEngine", dependencies: ["CFreeTubePython"]),
        .target(
            name: "CFFmpegTool",
            dependencies: ["FFmpeg"],
            linkerSettings: [
                .linkedLibrary("z"),
                .linkedFramework("AudioToolbox"),
                .linkedFramework("CoreFoundation"),
                .linkedFramework("CoreMedia"),
                .linkedFramework("CoreVideo"),
                .linkedFramework("Security"),
                .linkedFramework("VideoToolbox"),
            ]
        ),
        .target(name: "FFmpegSupport", dependencies: ["CFFmpegTool"]),
    ],
    swiftLanguageModes: [.v5]
)
