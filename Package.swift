// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "GModel",
    platforms: [.macOS(.v14)],
    targets: [
        .executableTarget(
            name: "GModel",
            path: "Sources/GModel",
            exclude: ["Assets.xcassets"]
        )
    ]
)
