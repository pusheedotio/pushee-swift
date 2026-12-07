#if canImport(UIKit) && os(iOS)
import UIKit

/// An app delegate that hands the APNs token to Pushee. No method swizzling.
///
/// SwiftUI:
/// ```swift
/// @main struct MyApp: App {
///     @UIApplicationDelegateAdaptor(PusheeAppDelegate.self) var appDelegate
///     init() { _ = Pushee(appKey: "pk_...") }
///     ...
/// }
/// ```
///
/// UIKit: make your `AppDelegate` a subclass (`class AppDelegate: PusheeAppDelegate`) and call `super`
/// if you override the remote-notification methods. Apps that keep their own delegate forward
/// the token with `Pushee.didRegisterForRemoteNotifications(deviceToken:)` and background (silent) pushes
/// with `Pushee.didReceiveRemoteNotification(_:fetchCompletionHandler:)` instead.
open class PusheeAppDelegate: UIResponder, UIApplicationDelegate {
    open func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        Pushee.didRegisterForRemoteNotifications(deviceToken: deviceToken)
    }

    open func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        Pushee.didFailToRegisterForRemoteNotifications(error: error)
    }

    /// Hands silent pushes to the received listeners, then calls the completion handler.
    open func application(
        _ application: UIApplication,
        didReceiveRemoteNotification userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        Pushee.didReceiveRemoteNotification(userInfo, fetchCompletionHandler: completionHandler)
    }
}
#endif
