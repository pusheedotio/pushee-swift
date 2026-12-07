#if canImport(UserNotifications)
import Foundation
import PusheeCore
import UserNotifications

/// Registers notification categories. Replaceable in tests (the real one uses `UNUserNotificationCenter`).
public protocol PusheeCategoryRegistrar: Sendable {
    func categories() async -> Set<UNNotificationCategory>
    func setCategories(_ categories: Set<UNNotificationCategory>)
}

public struct SystemCategoryRegistrar: PusheeCategoryRegistrar {
    public init() {}
    public func categories() async -> Set<UNNotificationCategory> {
        await UNUserNotificationCenter.current().notificationCategories()
    }
    public func setCategories(_ categories: Set<UNNotificationCategory>) {
        UNUserNotificationCenter.current().setNotificationCategories(categories)
    }
}

/// The work of a Notification Service Extension for a Pushee push: attach `pushee.image`, build the action
/// buttons from `pushee.actions`, apply `pushee.badge_increment` to the shared badge count, report `received`. Use it through `PusheeNotificationServiceExtension`,
/// or call `process(_:)` from your own `UNNotificationServiceExtension`.
public final class PusheeNotificationServiceHandler: @unchecked Sendable {
    public typealias AttachmentFactory = @Sendable (URL) throws -> UNNotificationAttachment

    private let configuration: PusheeServiceConfiguration
    private let transport: HTTPTransport
    private let imageTransport: HTTPTransport
    private let secureStore: SecureStore
    private let keyValueStore: KeyValueStore
    private let registrar: PusheeCategoryRegistrar
    private let attachmentFactory: AttachmentFactory
    private let clock: PusheeClock
    private let logger: PusheeLogger

    public convenience init(configuration: PusheeServiceConfiguration = .fromInfoPlist(), logger: PusheeLogger = PusheeLogger()) {
        let keyValueStore = UserDefaultsStore(suiteName: configuration.appGroup)
        let shared = PusheeSharedConfiguration.load(from: keyValueStore)
        self.init(
            configuration: configuration,
            transport: URLSessionTransport(timeout: configuration.eventTimeout),
            imageTransport: URLSessionTransport(timeout: configuration.imageTimeout),
            secureStore: KeychainStore(accessGroup: configuration.keychainAccessGroup ?? shared?.keychainAccessGroup),
            keyValueStore: keyValueStore,
            registrar: SystemCategoryRegistrar(),
            logger: logger
        )
    }

    public init(
        configuration: PusheeServiceConfiguration,
        transport: HTTPTransport,
        imageTransport: HTTPTransport? = nil,
        secureStore: SecureStore,
        keyValueStore: KeyValueStore,
        registrar: PusheeCategoryRegistrar,
        attachmentFactory: AttachmentFactory? = nil,
        clock: PusheeClock = SystemClock(),
        logger: PusheeLogger = PusheeLogger()
    ) {
        self.configuration = configuration
        self.transport = transport
        self.imageTransport = imageTransport ?? transport
        self.secureStore = secureStore
        self.keyValueStore = keyValueStore
        self.registrar = registrar
        self.attachmentFactory = attachmentFactory ?? { url in
            try UNNotificationAttachment(identifier: "pushee-image", url: url, options: nil)
        }
        self.clock = clock
        self.logger = logger
    }

    /// Returns the content to show. Never throws: whatever fails (image, event) is left out and the push is
    /// shown with what worked. `partial` receives the content as soon as the category is set (use it as the
    /// best attempt in `serviceExtensionTimeWillExpire`).
    public func process(
        _ content: UNNotificationContent,
        partial: (@Sendable (UNNotificationContent) -> Void)? = nil
    ) async -> UNNotificationContent {
        guard let mutable = content.mutableCopy() as? UNMutableNotificationContent else { return content }
        let notification = PusheeNotification(userInfo: content.userInfo)
        guard notification.isPusheeNotification else { return content }

        async let received: Void = reportReceivedIfEnabled(notification)

        // Badge option `increment` (`pushee.badge_increment`): only the extension knows the count.
        if let badge = PusheeBadgeCount.apply(userInfo: content.userInfo, in: keyValueStore) {
            mutable.badge = NSNumber(value: badge)
        }

        if !notification.actions.isEmpty {
            let category = PusheeCategories.category(for: notification.actions, openApp: configuration.actionsOpenApp)
            await register(category)
            mutable.categoryIdentifier = category.identifier
        }
        partial?(mutable.copy() as? UNNotificationContent ?? mutable)

        if let imageURL = notification.imageURL {
            do {
                let downloader = PusheeImageDownloader(transport: imageTransport, timeout: configuration.imageTimeout, maxBytes: configuration.maxImageBytes)
                let file = try await downloader.download(imageURL)
                mutable.attachments = [try attachmentFactory(file)]
            } catch {
                logger.warning("Pushee image not attached: \(error)")
            }
        }
        _ = await received
        return mutable
    }

    private func register(_ category: UNNotificationCategory) async {
        let existing = await registrar.categories()
        let order = keyValueStore.decode([String].self, forKey: PusheeCategories.orderKey) ?? []
        if existing.contains(where: { $0.identifier == category.identifier }) {
            keyValueStore.encode(order.filter { $0 != category.identifier } + [category.identifier], forKey: PusheeCategories.orderKey)
            return
        }
        let merged = PusheeCategories.merged(existing: existing, adding: category, order: order)
        registrar.setCategories(merged.categories)
        keyValueStore.encode(merged.order, forKey: PusheeCategories.orderKey)
    }

    private func reportReceivedIfEnabled(_ notification: PusheeNotification) async {
        guard configuration.reportsReceived, let id = notification.id else { return }
        _ = await reportReceived(notificationId: id)
    }

    /// Sends `received` once with a short timeout. When that is not possible now (offline, not registered
    /// yet, 401, 5xx, 429) the event goes to the shared queue and the app sends it later.
    /// Returns true when the server accepted it.
    @discardableResult
    public func reportReceived(notificationId: String) async -> Bool {
        let queue = EventQueueStore(store: keyValueStore)
        let event = PendingEvent(notificationId: notificationId, type: .received, action: nil, createdAt: clock.now)
        let keychain = PusheeKeychain(store: secureStore)
        // Privacy consent required and missing (or revoked) in the app: send and keep nothing.
        if keychain.string(PusheeKeychain.Key.sendingBlocked) == "true" {
            logger.info("Pushee extension: no privacy consent; not reporting received.")
            return false
        }
        guard let endpoint = configuration.endpoint(shared: PusheeSharedConfiguration.load(from: keyValueStore)),
              let subscriberId = keychain.subscriberId,
              let credentials = try? keychain.credentials() else {
            logger.info("Pushee extension: not configured or device not registered yet; queueing the received event for the app.")
            queue.append(event, now: clock.now)
            return false
        }
        logger.redactor.register(credentials.secret)
        logger.redactor.register(endpoint.appKey)
        let api = PusheeAPIClient(endpoint: endpoint, transport: transport)
        do {
            try await api.sendEvent(subscriberId: subscriberId, deviceSecret: credentials.secret, notificationId: notificationId, type: .received, action: nil)
            return true
        } catch let error as PusheeError {
            switch error {
            case .validation, .notFound, .http:
                logger.warning("Pushee extension: received event rejected: \(error)")
            default:
                logger.info("Pushee extension: received event queued for the app: \(error)")
                queue.append(event, now: clock.now)
            }
            return false
        } catch {
            queue.append(event, now: clock.now)
            return false
        }
    }
}

#if os(iOS)
/// Subclass this as the principal class of your Notification Service Extension target:
///
/// ```swift
/// import PusheeNotificationService
/// final class NotificationService: PusheeNotificationServiceExtension {}
/// ```
///
/// Configuration comes from the extension's Info.plist (`PusheeAppGroup`, `PusheeKeychainAccessGroup`,
/// optionally `PusheeAppKey`); override `serviceConfiguration` to set it in code.
open class PusheeNotificationServiceExtension: UNNotificationServiceExtension {
    /// The content handler and best attempt, shared with the background task (not `self`, so subclasses
    /// need no Sendable annotations).
    private final class Delivery: @unchecked Sendable {
        private let lock = NSLock()
        private var contentHandler: ((UNNotificationContent) -> Void)?
        private var bestAttempt: UNNotificationContent

        init(contentHandler: @escaping (UNNotificationContent) -> Void, initial: UNNotificationContent) {
            self.contentHandler = contentHandler
            self.bestAttempt = initial
        }

        func update(_ content: UNNotificationContent) {
            lock.lock(); bestAttempt = content; lock.unlock()
        }

        /// Calls the content handler once; later calls do nothing.
        func deliver(_ content: UNNotificationContent? = nil) {
            lock.lock()
            let handler = contentHandler
            contentHandler = nil
            let value = content ?? bestAttempt
            lock.unlock()
            handler?(value)
        }
    }

    private var delivery: Delivery?
    private var work: Task<Void, Never>?

    open var serviceConfiguration: PusheeServiceConfiguration { .fromInfoPlist() }

    open override func didReceive(_ request: UNNotificationRequest, withContentHandler contentHandler: @escaping (UNNotificationContent) -> Void) {
        let delivery = Delivery(contentHandler: contentHandler, initial: request.content)
        self.delivery = delivery
        let handler = PusheeNotificationServiceHandler(configuration: serviceConfiguration)
        let content = request.content
        work = Task {
            let result = await handler.process(content) { partial in delivery.update(partial) }
            delivery.deliver(result)
        }
    }

    /// iOS is about to kill the extension: show what is ready (with the buttons, possibly without the image).
    open override func serviceExtensionTimeWillExpire() {
        work?.cancel()
        delivery?.deliver()
    }
}
#endif
#endif
