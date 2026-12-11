// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "Parley",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "ObjCExceptions", path: "Sources/ObjCExceptions"),
        .executableTarget(name: "Parley", dependencies: ["ObjCExceptions"], path: "Sources/Parley"),
    ]
)
