// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "MetadataKit",
    defaultLocalization: "en",
    platforms: [.macOS(.v15)],
    products: [.library(name: "MetadataKit", targets: ["MetadataKit"])],
    targets: [
        .target(name: "MetadataKit", resources: [.process("Localizable.xcstrings")]),
        .testTarget(
            name: "MetadataKitTests",
            dependencies: ["MetadataKit"],
            resources: [.copy("Fixtures")]
        ),
    ]
)
