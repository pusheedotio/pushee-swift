// swift-tools-version:5.9
import PackageDescription

// The example app's sources. SwiftPM cannot build an iOS .app bundle or an app extension, so on iOS these
// sources go into an Xcode app target and a Notification Service Extension target (see README.md).
// On macOS `swift run PusheeExample` is a small command-line check against Pushee.
let package = Package(
    name: "PusheeExample",
    platforms: [.iOS(.v15), .macOS(.v12)],
    products: [
        .executable(name: "PusheeExample", targets: ["PusheeExample"]),
        .library(name: "PusheeExampleNotificationService", targets: ["PusheeExampleNotificationService"]),
    ],
    dependencies: [
        .package(name: "Pushee", path: ".."),
    ],
    targets: [
        .executableTarget(
            name: "PusheeExample",
            dependencies: [.product(name: "Pushee", package: "Pushee")]
        ),
        .target(
            name: "PusheeExampleNotificationService",
            dependencies: [.product(name: "PusheeNotificationService", package: "Pushee")]
        ),
    ]
)
