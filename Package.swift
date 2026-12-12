// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "R5Sync",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "R5Sync",
            path: "Sources/R5Sync",
            linkerSettings: [.linkedFramework("ImageCaptureCore"), .linkedFramework("NetFS"), .linkedFramework("Photos")]
        ),
        .testTarget(name: "R5SyncTests", dependencies: ["R5Sync"], path: "Tests/R5SyncTests")
    ]
)
