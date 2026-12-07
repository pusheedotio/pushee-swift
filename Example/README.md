# Pushee example app

SwiftPM cannot produce an iOS `.app` or an app extension, so this folder holds the example's sources plus a
macOS command-line check. Nothing here needs an `.xcodeproj` checked in.

| Path | What |
| --- | --- |
| `Sources/PusheeExample/ExampleApp.swift`, `ExampleModel.swift`, `ContentView.swift` | SwiftUI app (iOS): permission, subscriber id, login/logout with an identity-hash provider, tags, closure and `async` listeners, deep link from `data` |
| `Sources/PusheeExample/CommandLine.swift` | macOS only: `swift run PusheeExample` pings Pushee with your app key (and, with `--register-test-device`, registers a random fake token, sets a tag and sends an event; development projects only) |
| `Sources/PusheeExampleNotificationService/NotificationService.swift` | The Notification Service Extension: a one-line subclass, and the same with your own extension class |
| `Config/` | Entitlements of both targets and the extension's Info.plist keys |

## Build checks without Xcode UI

```bash
cd Example
swift build                                   # macOS (the CLI; the iOS sources are compiled out)
PUSHEE_APP_KEY=pk_... swift run PusheeExample
xcodebuild -scheme PusheeExample -destination 'generic/platform=iOS Simulator' build
xcodebuild -scheme PusheeExampleNotificationService -destination 'generic/platform=iOS Simulator' APPLICATION_EXTENSION_API_ONLY=YES build
```

## Running it on an iPhone

1. Xcode, File, New, Project, iOS **App** (SwiftUI, bundle id = the one registered in Pushee). Delete the generated `App` and `ContentView` files.
2. Add the package `https://github.com/pusheedotio/pushee-swift` (or, to try local changes, this repository's root folder with File, Add Package Dependencies, Add Local...) and link **Pushee** to the app target.
3. Drag the three files from `Sources/PusheeExample` (not `CommandLine.swift`, it is compiled out on iOS anyway) into the app target.
4. Set `ExampleConfiguration` in `ExampleApp.swift`: app key, App Group, Keychain group (with your Team ID prefix).
5. Capabilities of the app: Push Notifications, App Groups, Keychain Sharing (see `Config/PusheeExample.entitlements`).
6. File, New, Target, **Notification Service Extension**. Link **PusheeNotificationService** (only that) to it, replace its `NotificationService.swift` with the one from `Sources/PusheeExampleNotificationService`, add App Groups and Keychain Sharing with the same values, and merge `Config/NotificationService-Info.plist` into its Info.plist.
7. Run on a device, tap "Ask for notification permission", then send a push with an image and buttons from the dashboard. Tapping it logs `opened ... action=tap`; a button logs its id.
