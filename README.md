# Pushee Swift SDK

[![CI](https://github.com/pusheedotio/pushee-swift/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/pusheedotio/pushee-swift/actions/workflows/ci.yml)

Push notifications for iOS apps through Pushee. iOS 15+, Swift 5.9+, SwiftPM. No dependencies.

Three libraries:

| Product | Link it into | Does |
| --- | --- | --- |
| `Pushee` | the app target | permission, APNs token, device registration, external id (login/logout, identity verification), tags, `received` / `clicked` events, custom events (`trackEvent(name:)`), listeners, offline queue and retries, Live Activity tokens |
| `PusheeNotificationService` | the Notification Service Extension target | attaches `pushee.image`, builds the action buttons from `pushee.actions`, reports `received` |
| `PusheeLiveActivities` | the widget extension that draws your Live Activities | the attribute types: `PusheeActivityAttributes`, `PusheeLiveActivityAttributes`, `PusheeJSONValue` |

`Pushee` uses `UIApplication`, so it must not be linked into an extension. `PusheeNotificationService` and `PusheeLiveActivities` are extension-safe. `Pushee` re-exports `PusheeLiveActivities`, so the app needs only `import Pushee`.

Docs: <https://pushee.io/docs/quickstart-swift>. MIT licensed.

## Quickstart: 10 minutes to the first push

You need: a Pushee project, an Apple Developer account, a real iPhone (the simulator is not a reliable push target), Xcode 15+.

### 1. Upload your APNs key to Pushee (2 min)

1. In the Apple Developer portal, Certificates, IDs & Profiles, **Keys**, create a key with **Apple Push Notifications service (APNs)** enabled. Download the `.p8` file (it can be downloaded only once) and note its **Key ID** and your **Team ID** (top right of the portal).
2. In the Pushee dashboard, open your project, **Apps**, **Add iOS app**: enter the app's **Bundle ID**, the **Key ID**, the **Team ID** and upload the **APNs auth key (.p8 file)**. Click **Verify credentials**.
3. On the API keys page copy the **App key (public, for SDKs)** (`pk_...`). Never put a REST key (`sk_...`) into an app.

One `.p8` key works for both the sandbox and the production APNs host; the SDK tells Pushee which one this build needs (`apns_environment`).

### 2. Add the package and capabilities (3 min)

1. Xcode, File, **Add Package Dependencies...**, add `https://github.com/pusheedotio/pushee-swift` (dependency rule: up to next major from `1.3.0`), and add the **Pushee** library to your app target.
2. App target, Signing & Capabilities:
   - **Push Notifications**.
   - **Background Modes** is not needed (Pushee sends alert pushes, no silent pushes).
   - For rich pushes (step 4): **App Groups** (for example `group.com.acme.app.pushee`) and **Keychain Sharing** (for example `com.acme.app.shared`).

### 3. Start the SDK (2 min)

SwiftUI:

```swift
import Pushee
import SwiftUI

@main
struct MyApp: App {
    @UIApplicationDelegateAdaptor(PusheeAppDelegate.self) private var appDelegate   // hands Pushee the APNs token

    init() {
        _ = Pushee(appKey: "pk_your_app_key", options: PusheeOptions(
            appGroup: "group.com.acme.app.pushee",                 // only with the extension
            keychainAccessGroup: "ABCDE12345.com.acme.app.shared"  // Team ID prefix + Keychain Sharing group
        ))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .task { _ = try? await Pushee.shared?.requestPermission() }
        }
    }
}
```

UIKit:

```swift
import Pushee
import UIKit

@main
class AppDelegate: PusheeAppDelegate {
    var window: UIWindow?
    var pushee: Pushee!

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {
        pushee = Pushee(appKey: "pk_your_app_key")
        return true
    }
}
```

Your own app delegate instead of `PusheeAppDelegate`: forward the token with
`Pushee.didRegisterForRemoteNotifications(deviceToken:)` and the failure with
`Pushee.didFailToRegisterForRemoteNotifications(error:)`. The SDK does not swizzle anything.

Create `Pushee` **early** (SwiftUI `App.init`, or the start of `didFinishLaunching`): it installs its
`UNUserNotificationCenterDelegate` then, which has to be in place when iOS delivers the tap that launched the app.

What happens at start, without further calls: the SDK creates the device secret and device id, stores them in the Keychain, calls `registerForRemoteNotifications()` (iOS issues a token even without permission), and registers the device with `notifications_enabled: false` until permission is granted. `requestPermission()` asks the user and registers again with `true`.

### 4. Send the first push (1 min)

Run the app on an iPhone from Xcode, allow notifications, then in the dashboard compose a notification to all subscribers, or from your server:

```bash
curl -X POST https://pushee.io/api/v1/notifications \
  -H 'Authorization: Bearer sk_your_rest_key' -H 'Content-Type: application/json' -H 'Accept: application/json' \
  -d '{"title":"Hello","body":"From Pushee","all":true,"image_url":"https://picsum.photos/600/400.jpg","actions":[{"id":"open","title":"Open"}]}'
```

(`image_url` and `actions` need the extension from step 5; other targeting options are in the [REST API reference](https://pushee.io/docs/rest-api).) An Xcode debug run uses the APNs **sandbox**; the SDK detects that from the provisioning profile.

### 5. Images and buttons: the Notification Service Extension (2 min)

Pushee sets `mutable-content: 1` whenever a push has an image or action buttons. Without an extension, neither appears.

1. File, New, Target..., **Notification Service Extension** (for example `NotificationService`). Do not activate its scheme.
2. Add the **PusheeNotificationService** library to the extension target (not `Pushee`).
3. Extension target capabilities: the same **App Groups** and **Keychain Sharing** entries as the app.
4. Replace the generated `NotificationService.swift` with:

   ```swift
   import PusheeNotificationService
   final class NotificationService: PusheeNotificationServiceExtension {}
   ```

5. Extension `Info.plist`, add:

   ```xml
   <key>PusheeAppGroup</key>
   <string>group.com.acme.app.pushee</string>
   <key>PusheeKeychainAccessGroup</key>
   <string>ABCDE12345.com.acme.app.shared</string>
   ```

   The app key reaches the extension through the App Group (the app writes it at start). You can also set `PusheeAppKey` in the extension's Info.plist.

The extension downloads `pushee.image` (https only, at most 10 MB) and attaches it, adds `pushee.badge_increment` (the badge option `increment`) to the badge count it keeps in the App Group and sets the push's badge (call `await pushee.setBadgeCount(0)` when the user has seen what it counted), registers a notification category for `pushee.actions` (identifier `pushee.<16 hex>`, derived from the button ids and titles) and sets it on the push, and sends `received` with a 5 s timeout. If that is not possible right now, the event is queued in the App Group and the app sends it later. Own extension class: call `PusheeNotificationServiceHandler().process(content)` (see `Example/Sources/PusheeExampleNotificationService`).

Sample entitlements and Info.plist entries are in [`Example/Config`](Example/Config).

## Users, tags, events

```swift
let pushee = Pushee.shared!

// After your own login. identityHash comes from YOUR server (see "Identity verification").
try await pushee.login(externalId: "user-42", identityHash: hashFromYourBackend)

// After logout: clears the external id, keeps the device (same secret).
try await pushee.logout()

// Tags merge with existing ones. Values: String, Int, Double, Bool (stored as strings).
try await pushee.setTags(["plan": "pro", "beta": true, "level": 7])
try await pushee.removeTags(["beta"])
```

### Custom events

```swift
// Properties: at most 20, flat. Values: String (up to 256 characters), Int, Double, Bool, nil.
try await pushee.trackEvent(name: "purchase", properties: ["sku": "A-1", "price": 9.99, "gift": false], value: 9.99)
try await pushee.trackEvent(name: "level_up")

// From an untyped dictionary (for example decoded JSON). Nested dictionaries / arrays throw.
try await pushee.trackEvent(name: "purchase", untypedProperties: json, value: total)
```

- `name`: 1 to 64 characters from `A-Z a-z 0-9 _ . : -`, case sensitive, not starting with `pushee_` (any case).
- `value`: optional finite number, at most 1e9 in absolute value (for example revenue).
- Invalid input throws `PusheeError.invalidArgument` at the call and is never queued. A valid event never throws for delivery: it is queued (persisted in the App Group / user defaults, at most 500, dropped after 24 hours), waits until the device is registered, and is sent to `POST /api/v1/sdk/devices/{id}/events` in batches of up to 50 with the usual retries (backoff on network errors and 5xx, `Retry-After` on 429, one re-registration on 401). A `422` rejects the whole batch: it is dropped and logged once, not retried.
- The server stamps the time on receipt; there is no client timestamp.
- **Attribution**: the SDK remembers the Pushee notification of the last tap / open it reported. Events tracked within 24 hours after it carry that notification's id (`notification`); the server checks the window again.

Every async call has a closure variant (`pushee.login(externalId:) { result in ... }`, completion on the main queue).

Errors: `PusheeError`. `.queued` means "could not be sent now (offline, 5xx, 429, not registered yet, or no privacy consent yet); the SDK retries it by itself, do not call again". Local validation (`.invalidArgument`) runs before anything is sent: tag keys `[A-Za-z0-9_.:-]{1,64}`, no `pushee_` prefix, values up to 256 characters, at most 100 tags per call; external id up to 255 characters without control characters; hash 64 hex characters.

### Message Center (inbox)

Notifications sent with `"inbox": true` also land in a persistent inbox. Its owner is the signed-in user when their external id is identity-verified (all their devices share one inbox), otherwise this device.

```swift
// Drop-in UI (SwiftUI). Put it in a navigation container to show the "Mark all read" toolbar button.
NavigationView {
    PusheeInboxView(inbox: pushee.inbox) { message in
        if let link = message.deepLink, let url = URL(string: link) { openURL(url) }  // you decide where to go
    }
    .navigationTitle("Inbox")
}

// Your own rows (the rest - refresh, paging, swipe actions, tap handling - stays).
PusheeInboxView(inbox: pushee.inbox, onSelect: open) { message in
    MyRow(message: message)
}

// Badge: PusheeInbox is an ObservableObject (main actor).
@ObservedObject var inbox = Pushee.shared!.inbox
Text("\(inbox.unreadCount)")

// The calls behind it.
let page = try await pushee.inbox.list(limit: 20, cursor: nil, unreadOnly: false)  // messages, nextCursor, unreadCount
let more = try await pushee.inbox.list(cursor: page.nextCursor)
let unread = try await pushee.inbox.fetchUnreadCount()
try await pushee.inbox.markRead(message.id)
try await pushee.inbox.markUnread(message.id)
try await pushee.inbox.markAllRead()
try await pushee.inbox.delete(message.id)   // an already deleted message is not an error
```

- `PusheeInboxView`: unread dot, title, body, relative time and image per row; pull to refresh; the next page loads when the last row appears; a tap marks the message read and calls `onSelect`; swipe left to delete, swipe right to toggle read (also as VoiceOver actions); empty, loading and error states; system colors, so dark mode follows the app. Texts are in `PusheeInboxStrings` (English defaults, pass your own to localize).
- `PusheeInboxMessage`: `id`, `notificationId`, `title`, `body`, `imageURL` (https only), `data` (`[String: PusheeInboxValue]`, `deepLink` reads `data["deep_link"]`), `isRead`, `readAt`, `createdAt`.
- State (`@Published`): `messages`, `unreadCount`, `isLoading`, `isLoadingMore`, `hasLoaded`, `hasMore`, `lastError`; `refresh()` and `loadMore()` never throw (errors go to `lastError`). `markRead` / `markUnread` / `markAllRead` / `delete` change the state at once and restore it if the call fails.
- The unread count is fetched when `pushee.inbox` is first used, and refreshed when the app comes to the foreground, when a push arrives in the foreground, and after `login` / `logout` (the owner may change).
- The calls need a registered device (`PusheeError.notRegistered` before). They are retried like the other device calls (network, 5xx and 429 with backoff, one re-registration on 401) but never queued: a failure is thrown. `404` means an unknown, deleted or another owner's message (except for `delete`). Opening a message from the inbox does not report a push `opened` event.

### Listeners

```swift
// Closures, called on the main queue.
pushee.onNotificationOpened { open in
    if let link = open.notification.data["deep_link"] { router.open(link) }   // your own data key
    print(open.actionId ?? "tapped")                                           // button id, or nil for a tap
    print(open.launchURL as Any)                                               // the push's launch URL, if any
}
pushee.onNotificationReceived { notification in /* foreground, and silent pushes (notification.isSilent) */ }
pushee.onError { error in /* for you, never for the end user: 402 subscriber limit, 401, 404 unknown app, 422 */ }

// async/await
for await open in pushee.openedNotifications { ... }
for await notification in pushee.receivedNotifications { ... }
```

The tap that launched the app is kept until the first opened listener subscribes, so a listener set up after the first screen still gets it.

**Launch URL.** A tap on the notification body (not on a button) opens the push's launch URL (`pushee.url`) with `UIApplication.open`: http(s) in the browser or your universal-link handler, any other scheme as a deep link. `javascript:`, `data:`, `file:`, relative and unparsable URLs are never opened (logged and skipped). The URL is also on `open.launchURL` / `notification.launchURL`; set `PusheeOptions(opensLaunchURL: false)` to open it yourself.

**Silent pushes.** A silent push (`aps` with only `content-available: 1`) shows nothing and is delivered to `onNotificationReceived` / `receivedNotifications` with `notification.isSilent == true` and its `data`. It arrives through `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`: `PusheeAppDelegate` forwards it; with your own app delegate call `Pushee.didReceiveRemoteNotification(userInfo, fetchCompletionHandler: completionHandler)` from that method (it calls the completion handler). Enable the **Background Modes > Remote notifications** capability. iOS throttles background pushes and may drop them.

Events the SDK reports by itself:

| Event | When |
| --- | --- |
| `received` | A push arrives while the app is in the foreground (`willPresent`), or in the Notification Service Extension (pushes with an image or buttons) |
| `clicked` | The user taps the push (no `action`) or one of its buttons (`action` = the button id) |

`opened` is never sent automatically (the contract's `clicked` already covers a tap and implies `opened`); call `pushee.trackEvent(.opened, notificationId:)` if your app has another way to open a push. A plain push (no image, no buttons) that arrives in the background has no `received`: iOS does not wake the app for it.

### Your own `UNUserNotificationCenterDelegate`

The SDK becomes the notification-center delegate at start and forwards every call to the delegate that was set before. If you set yours later, either `pushee.notificationCenterDelegate.forwardingDelegate = yours; pushee.notificationCenterDelegate.install()`, or set `PusheeOptions(setsNotificationCenterDelegate: false)` and call `pushee.handleForegroundNotification(userInfo:)` from `willPresent` and `pushee.handleNotificationResponse(userInfo:actionIdentifier:)` from `didReceive`.

## Privacy consent (GDPR)

```swift
let pushee = Pushee(appKey: "pk_...", options: PusheeOptions(consentRequired: true))
try? await pushee.login(externalId: "user-42")   // throws .queued(.consentMissing); kept until consent
// later, from your consent dialog:
await pushee.setConsentGiven(true)                // persisted; registers now
```

- Until consent is given (now or on an earlier launch) the SDK makes **no request** to Pushee and stores nothing it would send: no device secret, no device id, no registration, no queued requests. It does not call `registerForRemoteNotifications()` at start either, so iOS does not fetch an APNs token from Apple; `setConsentGiven(true)` does that. (`requestPermission()` before consent shows the prompt and lets iOS fetch a token; the SDK keeps it in memory only.)
- **Kept:** `login`, `logout`, `setTags`, `removeTags` and the Live Activity token calls throw `PusheeError.queued(underlying: .consentMissing)` and are kept in memory (at most 200 calls), then replayed in order once consent is given. They are lost if the app is killed before that. Invalid input still throws `.invalidArgument` at once.
- **Dropped:** events (`trackEvent` for delivery and custom events, the automatic `received` / `clicked`). Listeners still get taps and foreground pushes. The Notification Service Extension sends and queues nothing either (it reads a flag the app keeps in the shared Keychain).
- **Revoking** (`setConsentGiven(false)` after consent): every further request stops at once (registration, foreground refreshes, token changes, queued work, background retries); calls made afterwards are kept in memory as before consent. Nothing is deleted on the server and the local **device secret is kept**: deleting it would erase nothing, and a new secret for a push token the server knows is locked out for good (contract rule 3). Consent given again resumes as the same device.
- `pushee.consentGiven` tells the current state. The decision is stored in the Keychain and never sent.
- **Erasing the data on the server** is done by **your backend** with the REST key: `DELETE /api/v1/users/{external_id}` removes all devices of a user (asynchronous), `DELETE /api/v1/subscribers/{id}` removes one device (send your backend `pushee.subscriberId` before revoking). There is no device-side delete endpoint.


## In-app messages

Modals, banners, full-screen takeovers and cards that you create in the dashboard (**In-app messages**) and that the SDK shows inside the running app. They need no push permission and no APNs. Nothing to set up: they work with the `Pushee` instance you already create.

```swift
let iam = pushee.inAppMessages

// Local trigger state (memory only, cleared when the process ends): `trigger` conditions match against it.
iam.addTrigger("level", 7)                    // String, Int, Double or Bool
iam.addTriggers(["vip": true, "plan": "pro"])
iam.removeTrigger("plan")
iam.clearTriggers()

// App events for `event` conditions. Local only, nothing is sent.
iam.triggerEvent("checkout_done")

// Nothing is shown while paused (for example during onboarding or a video).
iam.pause()
iam.resume()

// Called on the main queue for a button tap, before the SDK performs the action.
iam.onClick { click in
    print(click.messageId, click.buttonId, click.action)
}
```

How it works ([in-app messages](https://pushee.io/docs/in-app-messages) has the full model):

- **Session**: starts when the app becomes active for the first time in the process, and again when it comes back after at least 30 minutes in the background. At session start the SDK fetches the list (at most once a minute, `If-None-Match` with the cached `ETag`, the device's language) and evaluates the messages. On the very first launch the device is not registered yet when the app becomes active; the SDK fetches as soon as registration succeeds.
- **Offline**: the list is cached in the App Group / user defaults (body, `ETag`, subscriber id) and survives restarts; network errors, 5xx and 429 use the cached list. A 401 re-registers once and retries, like every device request.
- **Evaluation** at session start, every `triggerEvent`, every trigger change and when a `session_time` threshold is reached. Conditions: `session_start`, `event`, `trigger` (`eq`, `neq`, `gt`, `lt`, `exists`; `addTrigger("level", 7)` equals `"7"`) and `session_time`. Frequency (`once`, `every_session`, `interval`, `max_times`) uses the larger of the local and the server's shown count. One message at a time, the highest `priority` first (ties: the smallest id). The schedule window is re-checked on the device.
- **Layouts**: `modal`, `card` (over a dimmed overlay, a tap outside closes), `fullscreen`, `banner_top`, `banner_bottom` (touches outside the banner reach your app; swipe to close; `dismiss_after_seconds`). The SDK shows them with SwiftUI in its own window above your app's windows, in the message's light or dark colors following the system appearance. Images must be `https`.
- **Buttons**: `dismiss`; `open_url` and `deep_link` (`UIApplication.open`; a URL of your app's own scheme comes back through your URL handling, `onOpenURL` / `application(_:open:options:)`); `request_push_permission` (like `pushee.requestPermission()`); `set_tag` (through the tags call); `track_event` (a local `triggerEvent`). Every action closes the message.
- **Events**: `impression` when shown, `click` with the button id, `dismiss` for the close button, a tap outside, a swipe and `dismiss_after_seconds`. Sent with the usual retries; an event that still fails is dropped (it only leaves a counter short).
- A message with a layout, trigger, frequency or action type this SDK version does not know is skipped; the rest of the list stays usable.

## Identity verification

Without it, the external id is only asserted by the app: any installation can claim any external id. With it, your server proves the id:

1. Dashboard, project page, **Identity verification**: generate the identity secret. It stays on your server (`PUSHEE_IDENTITY_SECRET`), never in the app.
2. Your server, for the signed-in user only: `identity_hash = lowercase hex(HMAC-SHA256(key: identity secret, message: external id))`. Test vector: secret `test-secret`, id `user-42` gives `86a7fc2883ace458e6fe1fb45d4672e7a35adc38383b0e1b0870cd6a42d1ddd8`. PHP, Node and Python snippets: [server SDK docs](https://pushee.io/docs/sdk-node#identity-hash).
3. The app: `try await pushee.login(externalId: user.id, identityHash: hashFromYourServer)`.
4. So that devices verify again after a secret rotation (or after an operator changed the id), give the SDK a provider. It is called at most once per launch, when registration reports `identity.verified: false` while a user is signed in:

   ```swift
   pushee.identityHashProvider = { externalId in
       try await api.fetchPusheeIdentityHash()   // your authenticated endpoint
   }
   ```

   Without a provider the SDK calls `onIdentityVerificationNeeded` instead (when the project requires verification).

A `422` on `identity_hash` (`error.isIdentityHashRejected`) means the hash is wrong or stale: fetch a new one, do not repeat the request. Tags and other attributes are never covered by identity verification.

## Live Activities

iOS 16.1+ (push-to-start: iOS 17.2+). Pushee sends ActivityKit pushes to update and end your activities, and on iOS 17.2+ can start them with a push. The SDK registers the tokens those pushes need.

### Why two libraries

The widget extension that draws the activity must not link `Pushee` (it uses `UIApplication`), but it needs the attributes type. So the types live in the dependency-free, extension-safe `PusheeLiveActivities`; the ActivityKit glue that talks to Pushee (`pushee.liveActivities`) is in `Pushee`, which depends on `PusheeLiveActivities` and re-exports it.

### Setup

1. App target, Info.plist: `NSSupportsLiveActivities` = `YES`.
2. Add a **Widget Extension** (File, New, Target) with an `ActivityConfiguration` for your attributes type, and add the **PusheeLiveActivities** library to it. Your own attributes type goes into a file that both targets compile (or a shared module).
3. Nothing else: Live Activity pushes use the app's existing APNs key and the app's Push Notifications capability.

### Attributes contract

The activity type in the Pushee API is the Swift name of the attributes type, `String(describing: Attributes.self)` (it must match `^[A-Za-z_][A-Za-z0-9_.]{0,127}$`, so no generic types). When Pushee starts an activity with a push, it adds `"pushee": {"activity_id": "<id>"}` to the attributes JSON; that is how the app learns which Pushee activity the new one is. Your type receives it by adopting `PusheeActivityAttributes`, with an **optional** property named `pushee`:

```swift
import ActivityKit
import PusheeLiveActivities   // in the app, `import Pushee` is enough

struct DeliveryAttributes: ActivityAttributes, PusheeActivityAttributes {
    struct ContentState: Codable, Hashable {
        var status: String
        var minutesLeft: Int
    }
    var orderId: String
    var pushee: PusheeLiveActivityAttributeData?   // set by Pushee for push-started activities
}
```

The `content-state` of an update push and the `attributes` of a start push are decoded into these types by iOS, so their JSON keys must match your property names (dates are decoded the ActivityKit way, seconds since 2001-01-01; numbers or strings are simpler).

No own type? Use the built-in `PusheeLiveActivityAttributes` (activity type `PusheeLiveActivityAttributes`): free-form `data: [String: PusheeJSONValue]` in the attributes and in `ContentState`, so the JSON is `{"data": {...}}` in both places:

```swift
ActivityConfiguration(for: PusheeLiveActivityAttributes.self) { context in
    Text(context.state.data["status"]?.stringValue ?? "")
} dynamicIsland: { context in ... }
```

### Usage

Activity started by the app:

```swift
let activity = try Activity.request(
    attributes: DeliveryAttributes(orderId: "1042"),
    content: .init(state: .init(status: "Packed", minutesLeft: 40), staleDate: nil),
    pushType: .token
)
// "order-1042" is YOUR id for the activity (^[A-Za-z0-9._:-]{1,128}$); use it in the Pushee API to update or end it.
pushee.liveActivities.enter(activityId: "order-1042", activity: activity)
```

`enter` sends the activity's update token now and whenever iOS rotates it, and removes it from Pushee when the activity ends or is dismissed. `try await pushee.liveActivities.exit(activityId:)` removes it right away (for example when you end the activity yourself).

Activities started by Pushee (iOS 17.2+): call once at launch, after creating `Pushee`:

```swift
if #available(iOS 17.2, *) {
    pushee.liveActivities.setupPushToStart(for: DeliveryAttributes.self)
}
// or, with the built-in type (push-to-start from 17.2, observing activities from 16.1):
if #available(iOS 16.1, *) {
    pushee.liveActivities.setupDefault()
}
```

This registers the type's push-to-start token (and each new one), and every activity of that type that carries `pushee.activity_id`, running or new, is entered under that id automatically, so Pushee can update and end it. On iOS 16.1 to 17.1, `observeActivities(for:)` does the second half alone.

Without the ActivityKit glue (for example from your own observation code), the same calls take hex strings or the raw token bytes, each with a completion variant:

```swift
try await pushee.enterLiveActivity(activityId: "order-1042", activityType: "DeliveryAttributes", token: tokenData)
try await pushee.exitLiveActivity(activityId: "order-1042")
try await pushee.setPushToStartToken(pushToStartTokenData, activityType: "DeliveryAttributes")
try await pushee.removePushToStartToken(activityType: "DeliveryAttributes")
```

Behaviour: the SDK keeps the wanted and the sent state (App Group / user defaults) and sends only differences, so calling `enter` again with the same token sends nothing. Before the device is registered, changes are queued (`PusheeError.queued`) and sent after the registration; the same retry, offline and 401 rules as for tags apply; a `422` drops that one change. If the device gets a new subscriber id, all wanted tokens are sent again. Requests: `PUT`/`DELETE /api/v1/sdk/devices/{id}/live-activities/{activity_id}` and `PUT`/`DELETE /api/v1/sdk/devices/{id}/live-activity-types/{activity_type}/push-to-start`. Local validation: activity id `^[A-Za-z0-9._:-]{1,128}$`, type `^[A-Za-z_][A-Za-z0-9_.]{0,127}$`, token 16 to 400 hex characters.

## Behaviour details

- **Device secret**: 32 random bytes (`SecRandomCopyBytes`), base64url (43 characters), generated once and written to the Keychain together with the device id as one item (`kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly`, in the access group when configured) **before** the first registration. If the write fails, the SDK does not register and tries again at the next launch. The secret is never regenerated.
- **Registration**: at every launch, on every new APNs token (sent as lowercase hex), and when the permission changed (checked at every foreground). Parallel triggers share one request. Token rotation keeps the subscriber (same device id and secret). Timezone (IANA), language (`Locale.preferredLanguages.first`), country (2 letters), `sdk_version`, `app_version` (`CFBundleShortVersionString`), `os_version` (e.g. `17.4.1`) and `device_model` (the machine identifier, e.g. `iPhone15,2`) are sent each time, so an app or OS update is picked up at the next launch. A value that is empty or does not match the server's format (`[0-9A-Za-z.+_-]{1,32}` for the versions, `[0-9A-Za-z .,+_()-]{1,64}` for the model) is left out rather than sent.
- **APNs environment**: `sandbox` when the embedded provisioning profile says `aps-environment = development` (Xcode runs, development builds), otherwise `production` (TestFlight, App Store, and builds without a profile). Override with `PusheeOptions(apnsEnvironment:)`.
- **Retries**: network errors, timeouts and 5xx are retried with exponential backoff and jitter (1 s, 2 s, ...; 3 attempts inside a call), then queued and retried in the background (capped at 5 min, until the next launch, foreground or network change after 12 failures). 429 waits at least `Retry-After`; a long `Retry-After` is not waited for inside a call.
- **401** on tags, identity or events: the SDK registers once more with the same token and secret (that reactivates a deactivated device) and retries once; a second 401 is logged and dropped. **401 on registration** (the token is bound to another secret, or the app key is wrong): not retried in this launch; iOS has no way to force a new APNs token, so a device whose Keychain lost its secret stays locked out until iOS rotates the token. This is logged at error level.
- **402 `subscriber_limit_reached`**: registration of this device pauses for one hour (persisted across launches), logged once at error level with the code, and reported to `onError`. Never shown to the user. Registered devices are not affected.
- **404 / 422**: not retried; logged with the reason (404 at registration: no iOS app with this bundle id in the project).
- **Offline queue**: identity and tag changes wait (identity in the Keychain, because it can hold a hash; tags merged in the App Group / user defaults); events wait up to 6 hours (`eventMaxAge`, at most 200), deduplicated, then dropped. Custom events wait up to 24 hours (at most 500, the oldest dropped first), not deduplicated, and go out in batches of 50.
- **Logging**: unified logging, subsystem `io.pushee.sdk`, level `.warning` by default (`PusheeOptions(logLevel:logHandler:)`). The device secret, the push token, the app key and identity hashes are never written to a log line (a redactor removes them too, as a second line of defence).

## Limitations

- iOS only (`platform: ios`). macOS is supported only as a host for `swift build` / `swift test`; the SDK does nothing useful there.
- Sounds and TTL are applied by the system. Silent pushes report no `received` event.
- Action buttons open the app by default (`PusheeServiceConfiguration.actionsOpenApp`); the payload has no per-button option.
- `received` is reported only in the foreground or by the extension; without an extension, background pushes have no `received`.
- At most 32 Pushee categories stay registered (the newest).
- No method swizzling: you must use `PusheeAppDelegate` or forward the token yourself.
- No SDK call deletes a device (the contract has no such endpoint).

## Not verified on a device

Everything below compiles for iOS (`xcodebuild`, simulator and device SDK, extension-safe build of `PusheeNotificationService`) and the logic is unit tested, but it has **not** been run on a real iPhone with real APNs yet:

- receiving an APNs token, and that iOS issues one before permission is granted;
- the actual delivery of a push, foreground presentation, and tap / button handling through `UNUserNotificationCenterDelegate`, including the cold-start tap;
- `@UIApplicationDelegateAdaptor(PusheeAppDelegate.self)` delivering the token in a SwiftUI app;
- silent pushes waking the app through `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`, and `UIApplication.open` of a launch URL on a cold-start tap;
- the Notification Service Extension at runtime: image download within the time and memory budget, the category registered in the extension applying to the push being shown, `serviceExtensionTimeWillExpire`;
- Keychain sharing (access group) and App Group sharing between the app and the extension, and Keychain reads while the phone is locked after first unlock;
- APNs environment detection from `embedded.mobileprovision` on development, ad-hoc, TestFlight and App Store builds;
- events sent after a button that does not open the app (`actionsOpenApp = false`), where iOS gives the app only a short background time;
- network-change detection (`NWPathMonitor`) and the foreground re-check;
- Live Activities: `pushTokenUpdates`, `pushToStartTokenUpdates` and `activityUpdates` delivering tokens and push-started activities, the `pushee` attribute arriving in a push-started activity, and exit on end / dismissal (the ActivityKit glue compiles for iOS but has no unit tests, because ActivityKit does not run on the macOS test host);
- in-app messages on screen: the overlay window, the five layouts in light and dark mode, touches passing through around banners, swipe and auto-dismiss, and the session start from `didBecomeActive` / `willEnterForeground` (the logic, the HTTP calls and the evaluation are unit tested; the SwiftUI views are only compile-checked).

## Development

```bash
swift build
swift test                       # macOS host, no device needed
# iOS compile check and tests on a simulator:
xcodebuild -scheme Pushee-Package -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test
```

The tests use a mocked transport and check the wire format against the contract: paths, methods, headers (`X-Pushee-App-Key`, `X-Pushee-Device-Secret` only where required), exact JSON bodies, the error table (401, 402, 404, 405, 413, 422, 429 with `Retry-After`, 5xx), custom events (validation, batches of 50, 422 drop, attribution window), retries and backoff, 401 recovery, the 402 pause, the offline queue, identity re-verification, Live Activity token diffing, in-app message fetching (ETag, 304, 401), lenient decoding, trigger and frequency evaluation and events, and that no secret is ever logged. `ContractFixturesTests` replays the shared contract fixtures in `Tests/PusheeTests/Contract` (retry outcomes, tag and event validation, APNs payload parsing, launch URL safety), the same cases the Pushee server tests against its API. The example app is in [`Example`](Example).
