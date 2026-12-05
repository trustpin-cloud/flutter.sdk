// swift-tools-version: 6.1
import PackageDescription

let package = Package(
    name: "trustpin_attest",
    products: [
        .library(name: "trustpin-attest", targets: ["trustpin_attest"])
    ],
    dependencies: [
        // Same 8.0.x line as the trustpin_sdk plugin.
        .package(path: "/tmp/local/swift.sdk"),
    ],
    targets: [
        .target(
            name: "trustpin_attest",
            dependencies: [
                .product(name: "TrustPinKit", package: "swift.sdk"),
                .product(name: "TrustPinAttestKit", package: "swift.sdk")
            ]
        )
    ]
)
