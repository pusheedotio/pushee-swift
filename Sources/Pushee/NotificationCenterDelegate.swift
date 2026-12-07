#if canImport(UserNotifications)
import Foundation
import UserNotifications

/// The SDK's `UNUserNotificationCenterDelegate`. Reports `received` for foreground pushes and `clicked` for
/// taps, then forwards every call to `forwardingDelegate` (by default: the delegate that was set before
/// the SDK installed itself), so the app keeps full control over presentation and responses.
///
/// If your app sets `UNUserNotificationCenter.current().delegate` itself AFTER creating `Pushee`, either set
/// `pushee.notificationCenterDelegate.forwardingDelegate = yourDelegate` and call
/// `pushee.notificationCenterDelegate.install()` again, or forward from your delegate to
/// `Pushee.handleForegroundNotification(userInfo:)` / `handleNotificationResponse(userInfo:actionIdentifier:)`.
public final class PusheeNotificationCenterDelegate: NSObject, UNUserNotificationCenterDelegate, @unchecked Sendable {
    weak var pushee: Pushee?
    /// Receives every delegate call after the SDK handled it.
    public weak var forwardingDelegate: UNUserNotificationCenterDelegate?

    override init() {
        super.init()
    }

    /// Becomes the notification center's delegate, remembering the previous one for forwarding.
    public func install(center: UNUserNotificationCenter = .current()) {
        if let current = center.delegate, current !== self { forwardingDelegate = current }
        center.delegate = self
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        let userInfo = notification.request.content.userInfo
        let presentation = pushee?.handleForegroundNotification(userInfo: userInfo) ?? .default
        if let forward = forwardingDelegate,
           forward.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:willPresent:withCompletionHandler:))) {
            forward.userNotificationCenter?(center, willPresent: notification, withCompletionHandler: completionHandler)
            return
        }
        completionHandler(Self.presentationOptions(presentation))
    }

    public func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        pushee?.handleNotificationResponse(
            userInfo: response.notification.request.content.userInfo,
            actionIdentifier: response.actionIdentifier
        )
        if let forward = forwardingDelegate,
           forward.responds(to: #selector(UNUserNotificationCenterDelegate.userNotificationCenter(_:didReceive:withCompletionHandler:))) {
            forward.userNotificationCenter?(center, didReceive: response, withCompletionHandler: completionHandler)
            return
        }
        completionHandler()
    }

    #if os(iOS)
    public func userNotificationCenter(_ center: UNUserNotificationCenter, openSettingsFor notification: UNNotification?) {
        forwardingDelegate?.userNotificationCenter?(center, openSettingsFor: notification)
    }
    #endif

    static func presentationOptions(_ presentation: PusheeForegroundPresentation) -> UNNotificationPresentationOptions {
        var options: UNNotificationPresentationOptions = []
        if presentation.contains(.banner) { options.insert(.banner) }
        if presentation.contains(.list) { options.insert(.list) }
        if presentation.contains(.sound) { options.insert(.sound) }
        if presentation.contains(.badge) { options.insert(.badge) }
        return options
    }
}
#endif
