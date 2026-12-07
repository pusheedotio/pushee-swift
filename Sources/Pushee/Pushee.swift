@_exported import PusheeCore
@_exported import PusheeLiveActivities
import Foundation
#if canImport(UIKit)
import UIKit
#endif
#if canImport(Network)
import Network
#endif
#if canImport(UserNotifications)
import UserNotifications
#endif

/// The Pushee SDK.
///
/// ```swift
/// let pushee = Pushee(appKey: "pk_...")
/// try await pushee.requestPermission()
/// ```
///
/// Create it once, early: in the SwiftUI `App` initializer or at the start of
/// `application(_:didFinishLaunchingWithOptions:)`, so the notification-center delegate is in place
/// before iOS delivers the tap that launched the app. The instance is also available as `Pushee.shared`.
public final class Pushee: @unchecked Sendable {
    private static let sharedLock = NSLock()
    private static var _shared: Pushee?
    private static var pendingDeviceToken: Data?

    /// The most recently created instance.
    public static var shared: Pushee? {
        sharedLock.lock(); defer { sharedLock.unlock() }
        return _shared
    }

    let engine: PusheeEngine
    let inAppEngine: InAppEngine
    let listeners: ListenerRegistry
    let logger: PusheeLogger
    let options: PusheeOptions
    private let platform: PusheePlatform
    /// Opens a launch URL (`UIApplication.open`); replaced in tests.
    private let urlOpener: @Sendable (URL) async -> Void
    private let keyValueStore: KeyValueStore
    private let integratesWithSystem: Bool
    private var observers: [NSObjectProtocol] = []
    #if canImport(Network)
    private var pathMonitor: NWPathMonitor?
    #endif
    /// In-app messages: triggers, events, pause and the click listener.
    public let inAppMessages: PusheeInAppMessages
    #if canImport(UserNotifications)
    /// The SDK's notification-center delegate (strongly held here; the center holds it weakly).
    public let notificationCenterDelegate: PusheeNotificationCenterDelegate
    #endif
    #if canImport(ActivityKit) && os(iOS)
    /// ActivityKit integration: registers activity update tokens and push-to-start tokens (iOS 16.1+).
    public let liveActivities: PusheeLiveActivityManager
    #endif

    private let inboxLock = NSLock()
    private var _inbox: PusheeInbox?

    private let providerLock = NSLock()
    private var _identityHashProvider: (@Sendable (String) async throws -> String?)?

    /// Called with the signed-in user's external id when registration reports `identity.verified: false`
    /// (identity verification required, or used by the app). Fetch a fresh hash from YOUR backend and return
    /// it; the SDK then sends it. Called at most once per launch.
    public var identityHashProvider: (@Sendable (String) async throws -> String?)? {
        get { providerLock.lock(); defer { providerLock.unlock() }; return _identityHashProvider }
        set {
            providerLock.lock(); _identityHashProvider = newValue; providerLock.unlock()
            let engine = self.engine
            Task { await engine.setIdentityHashProvider(newValue) }
        }
    }

    /// Creates and starts the SDK. `appKey` is the project's public app key (`pk_...`).
    public convenience init(appKey: String, options: PusheeOptions = PusheeOptions()) {
        let logger = PusheeLogger(minimumLevel: options.logLevel, handler: options.logHandler)
        let keyValueStore = UserDefaultsStore(suiteName: options.appGroup)
        #if canImport(UIKit) && os(iOS)
        let platform: PusheePlatform = UIKitPlatform()
        let integrate = true
        #else
        let platform: PusheePlatform = InertPlatform()
        let integrate = false
        #endif
        let dependencies = EngineDependencies(
            transport: URLSessionTransport(timeout: options.requestTimeout),
            secureStore: KeychainStore(accessGroup: options.keychainAccessGroup),
            keyValueStore: keyValueStore,
            platform: platform,
            deviceInfo: SystemDeviceInfo(),
            logger: logger
        )
        self.init(appKey: appKey, options: options, dependencies: dependencies, integrateWithSystem: integrate, automaticBackgroundRetry: true)
    }

    init(
        appKey: String,
        options: PusheeOptions,
        dependencies: EngineDependencies,
        integrateWithSystem: Bool,
        automaticBackgroundRetry: Bool,
        callbackQueue: DispatchQueue = .main,
        inAppPresenter: InAppPresenter? = nil,
        urlOpener: (@Sendable (URL) async -> Void)? = nil
    ) {
        self.options = options
        self.urlOpener = urlOpener ?? { url in await Pushee.openURL(url) }
        self.logger = dependencies.logger
        self.platform = dependencies.platform
        self.keyValueStore = dependencies.keyValueStore
        self.integratesWithSystem = integrateWithSystem
        self.listeners = ListenerRegistry(callbackQueue: callbackQueue)

        let appIdentifier = options.appIdentifier ?? Bundle.main.bundleIdentifier
        let trimmedKey = appKey.trimmingCharacters(in: .whitespacesAndNewlines)
        var endpoint: PusheeEndpoint?
        if !trimmedKey.isEmpty {
            endpoint = PusheeEndpoint(appKey: trimmedKey, timeout: options.requestTimeout)
        }
        if !trimmedKey.hasPrefix("pk_") {
            dependencies.logger.warning("The app key does not start with pk_. Use the project's public app key, never a REST key.")
        }
        var configuration = EngineConfiguration(
            endpoint: endpoint,
            appIdentifier: appIdentifier,
            apnsEnvironment: options.apnsEnvironment ?? APNsEnvironmentDetector.detect()
        )
        configuration.retryPolicy = options.retryPolicy
        configuration.eventMaxAge = options.eventMaxAge
        configuration.automaticBackgroundRetry = automaticBackgroundRetry
        configuration.consentRequired = options.consentRequired
        self.engine = PusheeEngine(configuration: configuration, dependencies: dependencies)
        #if canImport(ActivityKit) && os(iOS)
        self.liveActivities = PusheeLiveActivityManager(engine: engine, logger: dependencies.logger)
        #endif

        let inAppLocal = InAppLocalState()
        let clicks = InAppClickListeners(callbackQueue: callbackQueue)
        let platform = dependencies.platform
        let pusheeEngine = self.engine
        let environment = InAppEnvironment(
            openURL: { url in await Pushee.openURL(url) },
            requestPushPermission: {
                _ = try? await platform.requestAuthorization(.default)
                await platform.registerForRemoteNotifications()
                _ = try? await pusheeEngine.registerIfNeeded()
            },
            clicked: { click in await clicks.emit(click) }
        )
        self.inAppEngine = InAppEngine(
            engine: engine,
            keyValueStore: dependencies.keyValueStore,
            local: inAppLocal,
            presenter: inAppPresenter ?? Pushee.defaultInAppPresenter(),
            environment: environment,
            clock: dependencies.clock,
            sleeper: dependencies.sleeper,
            logger: dependencies.logger
        )
        self.inAppMessages = PusheeInAppMessages(engine: inAppEngine, local: inAppLocal, clicks: clicks, logger: dependencies.logger)
        #if canImport(UserNotifications)
        self.notificationCenterDelegate = PusheeNotificationCenterDelegate()
        #endif

        // Shared, non-secret settings for the Notification Service Extension.
        if let endpoint, options.appGroup != nil {
            PusheeSharedConfiguration(appKey: endpoint.appKey, keychainAccessGroup: options.keychainAccessGroup)
                .save(to: dependencies.keyValueStore)
        }

        let listeners = self.listeners
        let engine = self.engine
        let inAppEngine = self.inAppEngine
        Task {
            await engine.setEventHandler { event in
                switch event {
                case let .error(error): listeners.emitError(error)
                case let .identityVerificationNeeded(externalId): listeners.emitIdentityNeeded(externalId)
                case .registered: Task { await inAppEngine.deviceRegistered() }
                }
            }
        }

        Pushee.sharedLock.lock()
        if Pushee._shared != nil {
            dependencies.logger.warning("A second Pushee instance was created; Pushee.shared now points to the new one.")
        }
        Pushee._shared = self
        let bufferedToken = Pushee.pendingDeviceToken
        Pushee.pendingDeviceToken = nil
        Pushee.sharedLock.unlock()

        #if canImport(UserNotifications)
        notificationCenterDelegate.pushee = self
        #endif
        let consentMissing = options.consentRequired && !PusheeEngine.storedConsent(in: dependencies.secureStore)
        if integrateWithSystem { integrate(requestToken: !consentMissing) }

        Task {
            await engine.start()
            if let bufferedToken { await engine.setDeviceToken(bufferedToken) }
        }
    }

    deinit {
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        #if canImport(Network)
        pathMonitor?.cancel()
        #endif
    }

    private func integrate(requestToken: Bool) {
        #if canImport(UIKit) && os(iOS)
        if options.setsNotificationCenterDelegate {
            notificationCenterDelegate.install()
        }
        // Without privacy consent iOS is not asked for an APNs token (that would contact Apple).
        if options.registersForRemoteNotifications && requestToken {
            let platform = self.platform
            Task { await platform.registerForRemoteNotifications() }
        }
        let engine = self.engine
        let inAppEngine = self.inAppEngine
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task {
                await engine.resetBackoff()
                await engine.refresh()
                await self?.inboxIfCreated?.refreshUnreadCountQuietly()
            }
            Task { await inAppEngine.appWillEnterForeground() }
        })
        // In-app sessions: the first activation of the process, and a foreground after >= 30 min away.
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { _ in
            Task { await inAppEngine.appDidBecomeActive() }
        })
        observers.append(NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
        ) { _ in
            Task { await inAppEngine.appDidEnterBackground() }
        })
        // Created while the app is already active (started late, e.g. by a cross-platform bridge or
        // after privacy consent): that activation was missed, so the first session starts now.
        DispatchQueue.main.async {
            guard UIApplication.shared.applicationState == .active else { return }
            Task { await inAppEngine.appDidBecomeActive() }
        }
        #endif
        #if canImport(Network)
        let monitor = NWPathMonitor()
        let networkEngine = self.engine
        let state = PathState()
        monitor.pathUpdateHandler = { path in
            if state.update(satisfied: path.status == .satisfied) {
                Task {
                    await networkEngine.resetBackoff()
                    await networkEngine.flush()
                }
            }
        }
        monitor.start(queue: DispatchQueue(label: "io.pushee.network"))
        pathMonitor = monitor
        #endif
    }

    private static func defaultInAppPresenter() -> InAppPresenter {
        #if canImport(UIKit) && os(iOS)
        return UIKitInAppPresenter()
        #else
        return NoInAppPresenter()
        #endif
    }

    /// `open_url` and `deep_link` actions: `UIApplication.open` (a URL of the app's own scheme comes back
    /// through the app's URL handling).
    private static func openURL(_ url: URL) async {
        #if canImport(UIKit) && os(iOS)
        await MainActor.run { UIApplication.shared.open(url) }
        #endif
    }

    // MARK: Permission and APNs token

    /// Asks for notification permission, registers for remote notifications and tells Pushee the result
    /// (`notifications_enabled`). Returns whether permission was granted.
    @discardableResult
    public func requestPermission(_ options: PusheeAuthorizationOptions = .default) async throws -> Bool {
        let granted = try await platform.requestAuthorization(options)
        await platform.registerForRemoteNotifications()
        _ = try? await engine.registerIfNeeded()
        return granted
    }

    /// Closure variant of `requestPermission(_:)`. The completion runs on the main queue.
    public func requestPermission(_ options: PusheeAuthorizationOptions = .default, completion: @escaping @Sendable (Result<Bool, Error>) -> Void) {
        Task {
            do {
                let granted = try await requestPermission(options)
                DispatchQueue.main.async { completion(.success(granted)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }

    /// The current notification permission.
    /// Sets the app icon's badge and the count the Notification Service Extension adds
    /// `pushee.badge_increment` to (shared through `PusheeOptions.appGroup`). Call `setBadgeCount(0)`
    /// when the user has seen what the badge counted, so the next increment starts from 0.
    public func setBadgeCount(_ count: Int) async {
        PusheeBadgeCount.set(count, in: keyValueStore)
        #if canImport(UserNotifications) && os(iOS)
        if integratesWithSystem, #available(iOS 16.0, *) {
            try? await UNUserNotificationCenter.current().setBadgeCount(max(0, count))
        }
        #endif
    }

    /// The badge count the Notification Service Extension keeps (see `setBadgeCount(_:)`).
    public var badgeCount: Int { PusheeBadgeCount.current(in: keyValueStore) }

    public func permissionStatus() async -> PusheePermissionStatus {
        await platform.authorizationStatus()
    }

    /// Forward `application(_:didRegisterForRemoteNotificationsWithDeviceToken:)` here when you do not use
    /// `PusheeAppDelegate`.
    public func didRegisterForRemoteNotifications(deviceToken: Data) {
        let engine = self.engine
        Task { await engine.setDeviceToken(deviceToken) }
    }

    /// Forward `application(_:didFailToRegisterForRemoteNotificationsWithError:)` here.
    public func didFailToRegisterForRemoteNotifications(error: Error) {
        logger.warning("APNs registration failed: \((error as NSError).domain) \((error as NSError).code). Check the Push Notifications capability and the aps-environment entitlement.")
    }

    /// Static entry point for app delegates: works before `Pushee` is created (the token is kept until then).
    public static func didRegisterForRemoteNotifications(deviceToken: Data) {
        sharedLock.lock()
        let instance = _shared
        if instance == nil { pendingDeviceToken = deviceToken }
        sharedLock.unlock()
        instance?.didRegisterForRemoteNotifications(deviceToken: deviceToken)
    }

    public static func didFailToRegisterForRemoteNotifications(error: Error) {
        shared?.didFailToRegisterForRemoteNotifications(error: error)
    }

    #if canImport(UIKit) && os(iOS)
    /// Forward `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)` here when you do not use
    /// `PusheeAppDelegate`. A silent push goes to the received listeners (see
    /// `handleBackgroundNotification(userInfo:)`); the completion handler is always called, after the
    /// listeners ran on the main queue (`.newData` for a silent push, `.noData` otherwise).
    public static func didReceiveRemoteNotification(
        _ userInfo: [AnyHashable: Any],
        fetchCompletionHandler completionHandler: @escaping (UIBackgroundFetchResult) -> Void
    ) {
        let delivered = shared?.handleBackgroundNotification(userInfo: userInfo) ?? false
        DispatchQueue.main.async { completionHandler(delivered ? .newData : .noData) }
    }
    #endif

    static func resetSharedForTesting() {
        sharedLock.lock()
        _shared = nil
        pendingDeviceToken = nil
        sharedLock.unlock()
    }

    // MARK: Privacy consent

    /// Records the user's privacy consent (persisted in the Keychain). Only has an effect when
    /// `PusheeOptions.consentRequired` is true. Giving consent registers the device and replays the identity
    /// and tag calls made meanwhile. Revoking it stops every further request; nothing is deleted on the
    /// server and the device secret is kept, so consent given again resumes as the same device. Erasing the
    /// server-side data is done by your backend (`DELETE /api/v1/users/{external_id}` or
    /// `DELETE /api/v1/subscribers/{id}`).
    public func setConsentGiven(_ given: Bool) async {
        let engine = self.engine
        await engine.setConsentGiven(given)
        #if canImport(UIKit) && os(iOS)
        if given, options.consentRequired, integratesWithSystem, options.registersForRemoteNotifications {
            await platform.registerForRemoteNotifications()
        }
        #endif
    }

    /// Closure variant of `setConsentGiven(_:)`. The completion runs on the main queue.
    public func setConsentGiven(_ given: Bool, completion: @escaping @Sendable () -> Void) {
        Task {
            await setConsentGiven(given)
            DispatchQueue.main.async { completion() }
        }
    }

    /// Whether privacy consent is currently given (always true without `PusheeOptions.consentRequired`).
    public var consentGiven: Bool {
        get async { await engine.sendingAllowed }
    }

    // MARK: State

    /// The subscriber id once the device is registered.
    public var subscriberId: String? {
        get async { await engine.subscriberId }
    }

    /// The identity state from the last registration.
    public var identityState: IdentityRequirement? {
        get async { await engine.identity }
    }

    /// Sends everything that is queued now (normally automatic: launch, foreground, network back).
    public func flush() async {
        await engine.resetBackoff()
        await engine.flush()
    }

    // MARK: Identity

    /// Sets the external id (your user id) after login. Pass `identityHash` (computed by YOUR server:
    /// lowercase hex HMAC-SHA256 of the external id with the project's identity secret) when the project
    /// uses identity verification. Throws `PusheeError.queued` when the call will be retried automatically.
    @discardableResult
    public func login(externalId: String, identityHash: String? = nil) async throws -> IdentityResult {
        let result = try await engine.login(externalId: externalId, identityHash: identityHash)
        await inboxIfCreated?.ownerChanged()
        return result
    }

    public func login(externalId: String, identityHash: String? = nil, completion: @escaping @Sendable (Result<IdentityResult, Error>) -> Void) {
        run(completion) { try await self.login(externalId: externalId, identityHash: identityHash) }
    }

    /// Clears the external id. The device stays registered and keeps its secret.
    @discardableResult
    public func logout() async throws -> IdentityResult {
        let result = try await engine.logout()
        await inboxIfCreated?.ownerChanged()
        return result
    }

    public func logout(completion: @escaping @Sendable (Result<IdentityResult, Error>) -> Void) {
        run(completion) { try await self.logout() }
    }

    // MARK: Tags

    /// Adds or changes tags (merged with the existing ones). Returns the device's full tag set.
    @discardableResult
    public func setTags(_ tags: [String: TagValue]) async throws -> [String: String] {
        try await engine.updateTags(tags.mapValues { .set($0) })
    }

    public func setTags(_ tags: [String: TagValue], completion: @escaping @Sendable (Result<[String: String], Error>) -> Void) {
        run(completion) { try await self.setTags(tags) }
    }

    /// Removes tags. Removing a tag that does not exist is not an error.
    @discardableResult
    public func removeTags(_ keys: [String]) async throws -> [String: String] {
        try await engine.updateTags(Dictionary(keys.map { ($0, PendingTagChange.remove) }, uniquingKeysWith: { first, _ in first }))
    }

    public func removeTags(_ keys: [String], completion: @escaping @Sendable (Result<[String: String], Error>) -> Void) {
        run(completion) { try await self.removeTags(keys) }
    }

    // MARK: Live Activities

    /// Registers (or replaces) this device's update token for a Live Activity. `activityId` is your id for the
    /// activity (`^[A-Za-z0-9._:-]{1,128}$`), used in the Pushee API to update or end it; `activityType` is the
    /// Swift name of its `ActivityAttributes` type; `token` is the lowercase hex of `Activity.pushTokenUpdates`.
    /// Sending the same token again does nothing. Throws `PusheeError.queued` when the call will be retried
    /// automatically (e.g. before the device is registered). With ActivityKit, prefer
    /// `liveActivities.enter(activityId:activity:)`, which follows token changes and the end of the activity.
    public func enterLiveActivity(activityId: String, activityType: String, token: String) async throws {
        try await engine.enterLiveActivity(activityId: activityId, activityType: activityType, token: token)
    }

    /// `token` is the raw bytes from `Activity.pushTokenUpdates`.
    public func enterLiveActivity(activityId: String, activityType: String, token: Data) async throws {
        try await enterLiveActivity(activityId: activityId, activityType: activityType, token: PushToken.hex(token))
    }

    public func enterLiveActivity(activityId: String, activityType: String, token: String, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        run(completion) { try await self.enterLiveActivity(activityId: activityId, activityType: activityType, token: token) }
    }

    public func enterLiveActivity(activityId: String, activityType: String, token: Data, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        run(completion) { try await self.enterLiveActivity(activityId: activityId, activityType: activityType, token: token) }
    }

    /// The activity ended: removes its update token from Pushee. Unknown ids are not an error.
    public func exitLiveActivity(activityId: String) async throws {
        try await engine.exitLiveActivity(activityId: activityId)
    }

    public func exitLiveActivity(activityId: String, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        run(completion) { try await self.exitLiveActivity(activityId: activityId) }
    }

    /// Registers the push-to-start token of an `ActivityAttributes` type (iOS 17.2+,
    /// `Activity<T>.pushToStartTokenUpdates`), so Pushee can start activities of that type with a push.
    /// With ActivityKit, prefer `liveActivities.setupPushToStart(for:)`.
    public func setPushToStartToken(_ token: String, activityType: String) async throws {
        try await engine.setPushToStartToken(token, activityType: activityType)
    }

    public func setPushToStartToken(_ token: Data, activityType: String) async throws {
        try await setPushToStartToken(PushToken.hex(token), activityType: activityType)
    }

    public func setPushToStartToken(_ token: String, activityType: String, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        run(completion) { try await self.setPushToStartToken(token, activityType: activityType) }
    }

    public func setPushToStartToken(_ token: Data, activityType: String, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        run(completion) { try await self.setPushToStartToken(token, activityType: activityType) }
    }

    /// Removes the push-to-start token of an activity type: Pushee can no longer start activities of it here.
    public func removePushToStartToken(activityType: String) async throws {
        try await engine.removePushToStartToken(activityType: activityType)
    }

    public func removePushToStartToken(activityType: String, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        run(completion) { try await self.removePushToStartToken(activityType: activityType) }
    }

    // MARK: Events

    /// Reports an event for a Pushee notification. The SDK already reports `received` (foreground) and
    /// `clicked` (taps) itself; use this for other entry points.
    public func trackEvent(_ type: PusheeEventType, notificationId: String, action: String? = nil) async {
        await engine.track(type, notificationId: notificationId, action: action)
    }

    /// Tracks a custom event (`purchase`, `level_up`, ...) for this device.
    ///
    /// ```swift
    /// try await pushee.trackEvent(name: "purchase", properties: ["sku": "A-1", "price": 9.99, "gift": false], value: 9.99)
    /// try await pushee.trackEvent(name: "level_up")
    /// ```
    ///
    /// - `name`: 1 to 64 characters from `A-Z a-z 0-9 _ . : -`, case sensitive, not starting with `pushee_`.
    /// - `properties`: at most 20, flat; keys like names; values a string (at most 256 characters), number,
    ///   boolean or null.
    /// - `value`: a finite number, at most 1e9 in absolute value (for example revenue).
    ///
    /// Invalid input throws `PusheeError.invalidArgument` and is not queued. Valid events are queued (persisted,
    /// up to 24 hours), wait for the device's registration, and are sent in batches of up to 50; delivery
    /// problems are not thrown. An event tracked within 24 hours after the user opened a Pushee notification
    /// carries that notification's id (attribution).
    public func trackEvent(name: String, properties: [String: PusheeEventProperty]? = nil, value: Double? = nil) async throws {
        try await engine.trackCustomEvent(name: name, properties: properties, value: value)
    }

    /// `trackEvent(name:properties:value:)` with untyped properties (`String`, `Bool`, numbers, `NSNull`), for
    /// example from a JSON dictionary. Nested dictionaries and arrays throw `PusheeError.invalidArgument`.
    public func trackEvent(name: String, untypedProperties: [String: Any], value: Double? = nil) async throws {
        let properties = try PusheeValidation.eventProperties(from: untypedProperties)
        try await engine.trackCustomEvent(name: name, properties: properties, value: value)
    }

    /// Closure variant of `trackEvent(name:properties:value:)`. The completion runs on the main queue.
    public func trackEvent(name: String, properties: [String: PusheeEventProperty]? = nil, value: Double? = nil, completion: @escaping @Sendable (Result<Void, Error>) -> Void) {
        run(completion) { try await self.trackEvent(name: name, properties: properties, value: value) }
    }

    // MARK: Notification handling (called by PusheeNotificationCenterDelegate, or by your own delegate)

    /// A push arrived while the app is in the foreground. Reports `received` and notifies listeners.
    /// Returns how to present it.
    @discardableResult
    public func handleForegroundNotification(userInfo: [AnyHashable: Any]) -> PusheeForegroundPresentation {
        let notification = PusheeNotification(userInfo: userInfo)
        if let id = notification.id {
            let engine = self.engine
            Task { await engine.track(.received, notificationId: id, action: nil) }
        }
        listeners.emitReceived(notification)
        if let inbox = inboxIfCreated {
            // The push may have put a message into the inbox.
            Task { @MainActor in await inbox.refreshUnreadCountQuietly() }
        }
        return options.foregroundPresentation
    }

    /// A remote notification arrived through `application(_:didReceiveRemoteNotification:fetchCompletionHandler:)`
    /// (forwarded by `PusheeAppDelegate` or `Pushee.didReceiveRemoteNotification(_:fetchCompletionHandler:)`).
    /// A silent push (`isSilent`) is handed to the received listeners and stream; no event is reported and
    /// nothing is shown. Any other push is ignored here (it reaches the listeners through the
    /// notification-center delegate). Returns whether the push was delivered as a silent push.
    @discardableResult
    public func handleBackgroundNotification(userInfo: [AnyHashable: Any]) -> Bool {
        let notification = PusheeNotification(userInfo: userInfo)
        guard notification.isSilent else { return false }
        listeners.emitReceived(notification)
        return true
    }

    /// The user tapped a push or one of its action buttons. Reports `clicked` (with `action` for a button)
    /// and notifies listeners. `actionIdentifier` is `UNNotificationResponse.actionIdentifier`. A tap on the
    /// notification body opens its launch URL unless `PusheeOptions.opensLaunchURL` is false.
    public func handleNotificationResponse(userInfo: [AnyHashable: Any], actionIdentifier: String) {
        guard actionIdentifier != PusheeActionIdentifier.dismiss else { return }
        let notification = PusheeNotification(userInfo: userInfo)
        let actionId = actionIdentifier == PusheeActionIdentifier.defaultTap ? nil : actionIdentifier
        if let id = notification.id {
            let engine = self.engine
            // Recorded now, so an event the app tracks from its opened listener is already attributed.
            engine.recordOpen(notificationId: id)
            Task { await engine.track(.clicked, notificationId: id, action: actionId) }
        }
        listeners.emitOpened(PusheeNotificationOpen(notification: notification, actionId: actionId))
        guard actionId == nil, options.opensLaunchURL else { return }
        if let url = notification.launchURL {
            let opener = urlOpener
            Task { await opener(url) }
        } else if (userInfo["pushee"] as? [String: Any])?["url"] != nil {
            logger.warning("Not opening the launch URL (pushee.url): it is empty, not an absolute URL, or uses an unsafe scheme.")
        }
    }

    // MARK: Inbox (Message Center)

    /// The Message Center of this device (or of the signed-in, identity-verified user). Created on first use;
    /// from then on its unread count is refreshed on foreground and when a push arrives in the foreground.
    ///
    /// ```swift
    /// let page = try await pushee.inbox.list(limit: 20)
    /// try await pushee.inbox.markRead(page.messages[0].id)
    /// ```
    @MainActor
    public var inbox: PusheeInbox {
        inboxLock.lock(); defer { inboxLock.unlock() }
        if let existing = _inbox { return existing }
        let created = PusheeInbox(engine: engine)
        _inbox = created
        Task { await created.refreshUnreadCountQuietly() }
        return created
    }

    var inboxIfCreated: PusheeInbox? {
        inboxLock.lock(); defer { inboxLock.unlock() }
        return _inbox
    }

    // MARK: Listeners

    /// Called on the main queue for every push that arrives while the app is in the foreground.
    @discardableResult
    public func onNotificationReceived(_ handler: @escaping @Sendable (PusheeNotification) -> Void) -> PusheeSubscription {
        listeners.addReceived(handler)
    }

    /// Called on the main queue when the user opens a push (also the one that launched the app).
    @discardableResult
    public func onNotificationOpened(_ handler: @escaping @Sendable (PusheeNotificationOpen) -> Void) -> PusheeSubscription {
        listeners.addOpened(handler)
    }

    /// Errors the app developer should see (402 subscriber limit, 401, 404 unknown app, 422). Never show
    /// them to the end user.
    @discardableResult
    public func onError(_ handler: @escaping @Sendable (PusheeError) -> Void) -> PusheeSubscription {
        listeners.addError(handler)
    }

    /// Registration reported `identity.verified: false` for the signed-in user and no `identityHashProvider`
    /// produced a hash. Call `login(externalId:identityHash:)` with a fresh hash.
    @discardableResult
    public func onIdentityVerificationNeeded(_ handler: @escaping @Sendable (String) -> Void) -> PusheeSubscription {
        listeners.addIdentityNeeded(handler)
    }

    /// `for await notification in pushee.receivedNotifications { ... }`
    public var receivedNotifications: AsyncStream<PusheeNotification> { listeners.receivedStream() }

    /// `for await open in pushee.openedNotifications { ... }`
    public var openedNotifications: AsyncStream<PusheeNotificationOpen> { listeners.openedStream() }

    // MARK: Helpers

    private func run<T>(_ completion: @escaping @Sendable (Result<T, Error>) -> Void, _ body: @escaping @Sendable () async throws -> T) {
        Task {
            do {
                let value = try await body()
                DispatchQueue.main.async { completion(.success(value)) }
            } catch {
                DispatchQueue.main.async { completion(.failure(error)) }
            }
        }
    }
}

/// `UNNotificationResponse.actionIdentifier` values with a system meaning.
public enum PusheeActionIdentifier {
    public static let defaultTap = "com.apple.UNNotificationDefaultActionIdentifier"
    public static let dismiss = "com.apple.UNNotificationDismissActionIdentifier"
}

private final class PathState: @unchecked Sendable {
    private let lock = NSLock()
    private var satisfied: Bool?

    /// True when the path became satisfied (not on the first report).
    func update(satisfied now: Bool) -> Bool {
        lock.lock(); defer { lock.unlock() }
        let becameSatisfied = satisfied == false && now
        satisfied = now
        return becameSatisfied
    }
}
