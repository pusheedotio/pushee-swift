#if os(iOS)
import PusheeNotificationService
import UserNotifications

/// The principal class of the Notification Service Extension target (NSExtensionPrincipalClass =
/// `$(PRODUCT_MODULE_NAME).NotificationService`). Everything is inherited: image attachment, action
/// buttons, `received` reporting. Settings come from the extension's Info.plist
/// (`PusheeAppGroup`, `PusheeKeychainAccessGroup`); override `serviceConfiguration` to set them in code.
final class NotificationService: PusheeNotificationServiceExtension {
    override var serviceConfiguration: PusheeServiceConfiguration {
        var configuration = PusheeServiceConfiguration.fromInfoPlist()
        // Example: buttons should not open the app.
        // configuration.actionsOpenApp = false
        configuration.eventTimeout = 5
        return configuration
    }
}

/// The same with your own extension class, if it must do more than Pushee's work:
final class CustomNotificationService: UNNotificationServiceExtension {
    private var contentHandler: ((UNNotificationContent) -> Void)?
    private var bestAttempt: UNNotificationContent?

    override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        self.contentHandler = contentHandler
        bestAttempt = request.content
        let handler = PusheeNotificationServiceHandler(configuration: .fromInfoPlist())
        Task {
            let content = await handler.process(request.content)
            // ... your own changes to `content` here ...
            self.contentHandler?(content)
            self.contentHandler = nil
        }
    }

    override func serviceExtensionTimeWillExpire() {
        if let bestAttempt { contentHandler?(bestAttempt) }
        contentHandler = nil
    }
}
#endif
