// swift-tools-version:5.10
import PackageDescription

let package = Package(
    name: "RDKit",
    platforms: [.macOS(.v14), .iOS(.v17)],
    products: [
        .library(name: "RDKit", targets: ["RDKit"]),
    ],
    targets: [
        .target(name: "RDKit"),
        .executableTarget(name: "rdcli", dependencies: ["RDKit"]),
        .testTarget(name: "RDKitTests", dependencies: ["RDKit"]),
    ]
)
