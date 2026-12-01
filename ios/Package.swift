// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "Getly",
    platforms: [
        .iOS(.v17)
    ],
    products: [
        .library(
            name: "Getly",
            targets: ["Getly"]
        )
    ],
    targets: [
        .target(
            name: "Getly",
            path: "Sources/Getly"
        )
    ]
)
