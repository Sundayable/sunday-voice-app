// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "CohereMLX",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "CohereMLXCore", targets: ["CohereMLXCore"]),
        .executable(name: "SundayVoiceCohereMLX", targets: ["SundayVoiceCohereMLX"]),
    ],
    dependencies: [
        .package(url: "https://github.com/ml-explore/mlx-swift", exact: "0.31.4"),
    ],
    targets: [
        .target(
            name: "CohereMLXCore",
            dependencies: [
                .product(name: "MLX", package: "mlx-swift"),
                .product(name: "MLXNN", package: "mlx-swift"),
                .product(name: "MLXFast", package: "mlx-swift"),
                .product(name: "MLXFFT", package: "mlx-swift"),
                .product(name: "MLXRandom", package: "mlx-swift"),
            ]
        ),
        .executableTarget(
            name: "SundayVoiceCohereMLX",
            dependencies: ["CohereMLXCore"]
        ),
    ]
)
