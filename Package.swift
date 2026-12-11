// swift-tools-version:6.2

import PackageDescription

let package = Package(
    name: "MediaRemoteAdapter",
    platforms: [
        .macOS(.v11)
    ],
    products: [
        .library(
            name: "MediaRemoteAdapter",
            type: .dynamic,
            targets: ["MediaRemoteAdapter"]),
    ],
    dependencies: [
        .package(url: "https://github.com/MxIris-Reverse-Engineering/OpenSoftLinking", from: "0.1.0"),
    ],
    targets: [
        .target(
            name: "MediaRemoteAdapter",
            dependencies: ["MediaRemoteAdapterObjC"],
            resources: [
                .copy("Resources/run.pl")
            ]
        ),
        .target(
            name: "MediaRemoteAdapterObjC",
            dependencies: [
                .product(name: "OpenSoftLinking", package: "OpenSoftLinking"),
            ]
        ),
        // A stand-in media player the probe tests launch; not part of any
        // product.
        .executableTarget(
            name: "NowPlayingStandIn",
            path: "Tests/NowPlayingStandIn"
        ),
        .testTarget(
            name: "MediaRemoteAdapterTests",
            dependencies: ["MediaRemoteAdapter"]
        ),
    ],
    swiftLanguageModes: [.v5],
)
