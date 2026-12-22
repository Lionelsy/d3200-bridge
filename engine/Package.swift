// swift-tools-version: 6.3
import PackageDescription

let package = Package(
    name: "pcm2text",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .executable(name: "pcm2text", targets: ["pcm2text"])
    ],
    dependencies: [
        .package(path: ".build/mlx-swift"),
        .package(path: ".build/mlx-audio-swift")
    ],
    targets: [
        .executableTarget(
            name: "pcm2text",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXAudioCore", package: "mlx-audio-swift"),
                .product(name: "MLXAudioSTT", package: "mlx-audio-swift")
            ],
            path: "Sources/pcm2text"
        )
    ]
)
