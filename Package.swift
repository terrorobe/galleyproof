// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "GalleyProof",
    platforms: [
        .macOS(.v14),
    ],
    products: [
        .executable(name: "GalleyProof", targets: ["GalleyProof"]),
    ],
    targets: [
        .executableTarget(
            name: "GalleyProof",
            resources: [
                .copy("Resources"),
            ]
        ),
        .testTarget(
            name: "GalleyProofTests",
            dependencies: ["GalleyProof"]
        ),
    ]
)
