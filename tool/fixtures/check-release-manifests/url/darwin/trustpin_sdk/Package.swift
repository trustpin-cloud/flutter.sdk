// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "trustpin_sdk",
    products: [
        .library(name: "trustpin-sdk", targets: ["trustpin_sdk"])
    ],
    dependencies: [
        .package(url: "https://github.com/trustpin-cloud/swift.sdk", .upToNextMinor(from: "8.0.0"))
    ],
    targets: [
        .target(
            name: "trustpin_sdk",
            dependencies: [
                .product(name: "TrustPinKit", package: "swift.sdk")
            ]
        )
    ]
)
