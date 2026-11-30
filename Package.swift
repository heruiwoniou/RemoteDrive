// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RemoteDrive",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .library(name: "RemoteDriveCore", targets: ["RemoteDriveCore"]),
        .executable(name: "remotedrivectl", targets: ["remotedrivectl"]),
        .executable(name: "remotedrive-askpass", targets: ["remotedrive-askpass"]),
        .executable(name: "remotedrive-unmount", targets: ["remotedrive-unmount"]),
        .executable(name: "RemoteDrive", targets: ["RemoteDriveApp"])
    ],
    targets: [
        .target(name: "RemoteDriveCore"),
        .executableTarget(
            name: "remotedrivectl",
            dependencies: ["RemoteDriveCore"]
        ),
        .executableTarget(
            name: "remotedrive-askpass",
            dependencies: ["RemoteDriveCore"]
        ),
        .executableTarget(
            name: "remotedrive-unmount",
            dependencies: ["RemoteDriveCore"]
        ),
        .executableTarget(
            name: "RemoteDriveApp",
            dependencies: ["RemoteDriveCore"]
        ),
        .testTarget(
            name: "RemoteDriveCoreTests",
            dependencies: ["RemoteDriveCore"]
        ),
        .testTarget(
            name: "RemoteDriveAppTests",
            dependencies: ["RemoteDriveApp", "RemoteDriveCore"]
        )
    ],
    swiftLanguageModes: [.v5]
)
