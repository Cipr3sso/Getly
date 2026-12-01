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
    dependencies: [
        .package(url: "https://github.com/warppipe/swift-torrent.git", revision: "79ab342c50621d69bce0d6f61228fcaf70c4ae48")
    ],
    targets: [
        .target(
            name: "Getly",
            dependencies: [
                .product(name: "SwiftTorrent", package: "swift-torrent")
            ],
            path: "Sources/Getly"
        )
    ]
)
