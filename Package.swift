// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "static-sim-cam",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "static-sim-cam", targets: ["static-sim-cam"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.5.0"),
    ],
    targets: [
        // Frame renderer + config parser, written in ObjC so the exact same
        // sources are compiled into the iOS-Simulator dylib (Injected/build.sh)
        // and into the macOS CLI (`static-sim-cam render`). Must never import
        // AVFoundation or any capture API — see Scripts/check-no-capture.sh.
        .target(
            name: "SSCRender",
            path: "Sources/SSCRender",
            publicHeadersPath: "include",
            cSettings: [.unsafeFlags(["-fobjc-arc"])],
            linkerSettings: [
                .linkedFramework("Foundation"),
                .linkedFramework("CoreGraphics"),
                .linkedFramework("CoreImage"),
                .linkedFramework("ImageIO"),
                .linkedFramework("CoreText"),
            ]
        ),
        .target(
            name: "StaticSimCamCore",
            dependencies: ["SSCRender"]
        ),
        .executableTarget(
            name: "static-sim-cam",
            dependencies: [
                "StaticSimCamCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .testTarget(
            name: "StaticSimCamCoreTests",
            dependencies: ["StaticSimCamCore", "SSCRender"]
        ),
    ]
)
