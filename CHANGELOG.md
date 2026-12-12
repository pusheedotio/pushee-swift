# Changelog

## 1.3.0

- Tags: when the project declared a type for a tag key and a value does not fit it, the server leaves that tag out and applies the others. The SDK now logs the left-out keys (never the values) at warning level instead of ignoring them; `setTags` still returns the device's tag set and does not fail. New: `PusheeAPIClient.updateTagsResult(subscriberId:deviceSecret:tags:)` and `TagUpdateResult.rejectedTags`.

## 1.2.0

- Launch URL: a tap on the notification body (not an action button) opens the push's `pushee.url` with `UIApplication.open` (http(s) in the browser or the app's universal-link handler, other schemes as deep links). Unsafe or unparsable URLs (`javascript:`, `data:`, `file:`, relative, empty) are logged and skipped. New: `PusheeOptions.opensLaunchURL` (default `true`), `PusheeNotification.launchURL`, `PusheeNotificationOpen.launchURL`, `PusheeLaunchURL.safeURL(_:)`. `clicked` is reported as before.
- Silent pushes: `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` hands a silent push (`aps` with only `content-available: 1`) to the received listeners and stream, then calls the completion handler. New: `PusheeNotification.isSilent`, `Pushee.handleBackgroundNotification(userInfo:)`, `Pushee.didReceiveRemoteNotification(_:fetchCompletionHandler:)` for apps with their own app delegate; `PusheeAppDelegate` forwards it. No `received` event is reported for silent pushes.
- Badge increment: the Notification Service Extension adds `pushee.badge_increment` to the badge count it keeps in the App Group (never below 0; a push with `aps.badge` records that value as the count) and sets the push's badge. New: `Pushee.setBadgeCount(_:)` and `Pushee.badgeCount`.
- Fixed: nothing is sent before a 429's `Retry-After` has passed.
- Fixed: tag values and external ids are counted in Unicode code points, like the server.

## 1.1.0

- First public release (Swift Package Manager: `https://github.com/pusheedotio/pushee-swift`).
- Fixed: an instance created while the app is already active (started late, for example by the Capacitor plugin or after privacy consent) now starts its first in-app message session at once instead of with the next return to the foreground.
- Removed: base URL option (`PusheeOptions.baseURL`, the `PusheeBaseURL` Info.plist key, `PusheeServiceConfiguration.baseURL`, `PusheeEndpoint.baseURL`); the SDK always talks to https://pushee.io.
