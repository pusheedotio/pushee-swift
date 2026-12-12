// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "Pushee",
    platforms: [
        .iOS(.v15),
        // macOS is supported only so that `swift build` / `swift test` run on a Mac host.
        .macOS(.v12),
    ],
    products: [
        .library(name: "Pushee", targets: ["Pushee"]),
        .library(name: "PusheeNotificationService", targets: ["PusheeNotificationService"]),
        .library(name: "PusheeLiveActivities", targets: ["PusheeLiveActivities"]),
    ],
    targets: [
        // Extension-safe code shared by the app SDK and the Notification Service Extension helper:
        // HTTP client, Keychain storage, device secret, event queue, payload parsing.
        .target(name: "PusheeCore"),
        // Live Activity attribute types (PusheeJSONValue, PusheeActivityAttributes, PusheeLiveActivityAttributes).
        // Extension-safe and dependency-free, so the widget extension that draws the activity can link it
        // without the app SDK. The ActivityKit glue that talks to Pushee lives in the Pushee target.
        .target(name: "PusheeLiveActivities"),
        // The app SDK. Uses UIApplication, so it must not be linked into an app extension.
        // Re-exports PusheeCore and PusheeLiveActivities.
        .target(name: "Pushee", dependencies: ["PusheeCore", "PusheeLiveActivities"]),
        // For the Notification Service Extension target only (extension-safe).
        .target(name: "PusheeNotificationService", dependencies: ["PusheeCore"]),
        // Contract/ is a copy of sdks/contract/fixtures (node sdks/contract/sync.mjs), replayed by ContractFixturesTests.
        .testTarget(name: "PusheeTests", dependencies: ["Pushee", "PusheeCore"], resources: [.copy("Contract")]),
        .testTarget(
            name: "PusheeNotificationServiceTests",
            dependencies: ["PusheeNotificationService", "PusheeCore"]
        ),
        .testTarget(name: "PusheeLiveActivitiesTests", dependencies: ["PusheeLiveActivities"]),
    ]
)
