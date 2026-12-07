import Foundation
import PusheeCore

/// How a push is shown while the app is in the foreground.
public struct PusheeForegroundPresentation: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let banner = PusheeForegroundPresentation(rawValue: 1 << 0)
    public static let list = PusheeForegroundPresentation(rawValue: 1 << 1)
    public static let sound = PusheeForegroundPresentation(rawValue: 1 << 2)
    public static let badge = PusheeForegroundPresentation(rawValue: 1 << 3)

    public static let `default`: PusheeForegroundPresentation = [.banner, .list, .sound]
}

/// SDK settings. Everything has a default; apps that use a Notification Service Extension set
/// `appGroup` and `keychainAccessGroup`.
public struct PusheeOptions: Sendable {
    /// The bundle id the app is registered with in Pushee. Default: `Bundle.main.bundleIdentifier`.
    public var appIdentifier: String?
    /// App Group shared with the Notification Service Extension (non-secret settings and the event queue).
    public var appGroup: String?
    /// Keychain access group shared with the extension, for example `ABCDE12345.com.acme.app.shared`.
    public var keychainAccessGroup: String?
    /// Nil: detected from the provisioning profile (see `APNsEnvironmentDetector`).
    public var apnsEnvironment: APNsEnvironment?
    public var logLevel: PusheeLogLevel
    /// Receives every SDK log line (already free of secrets). Default: unified logging.
    public var logHandler: PusheeLogHandler?
    /// How a Pushee push is shown while the app is in the foreground.
    public var foregroundPresentation: PusheeForegroundPresentation
    /// Set the SDK's `UNUserNotificationCenterDelegate` (it forwards to the delegate that was set before).
    public var setsNotificationCenterDelegate: Bool
    /// Call `registerForRemoteNotifications()` at start (an APNs token is issued even without permission).
    public var registersForRemoteNotifications: Bool
    /// Queued events older than this are dropped.
    public var eventMaxAge: TimeInterval
    public var retryPolicy: RetryPolicy
    /// Per-request timeout.
    public var requestTimeout: TimeInterval
    /// Privacy consent mode (e.g. GDPR). When true, the SDK sends nothing (no registration, no events, no
    /// identity or tag calls) and stores nothing it would send until `Pushee.setConsentGiven(true)` is called,
    /// now or on an earlier launch. Identity and tag calls made before are kept in memory and replayed.
    public var consentRequired: Bool
    /// Open the launch URL (`pushee.url`) when the user taps the notification body (not an action button):
    /// `UIApplication.open`, so http(s) goes to the browser or the app's universal-link handler and any other
    /// scheme is a deep link. Set to false to handle `PusheeNotificationOpen.launchURL` yourself.
    public var opensLaunchURL: Bool

    public init(
        appIdentifier: String? = nil,
        appGroup: String? = nil,
        keychainAccessGroup: String? = nil,
        apnsEnvironment: APNsEnvironment? = nil,
        logLevel: PusheeLogLevel = .warning,
        logHandler: PusheeLogHandler? = nil,
        foregroundPresentation: PusheeForegroundPresentation = .default,
        setsNotificationCenterDelegate: Bool = true,
        registersForRemoteNotifications: Bool = true,
        eventMaxAge: TimeInterval = 6 * 3600,
        retryPolicy: RetryPolicy = .default,
        requestTimeout: TimeInterval = 30,
        consentRequired: Bool = false,
        opensLaunchURL: Bool = true
    ) {
        self.appIdentifier = appIdentifier
        self.appGroup = appGroup
        self.keychainAccessGroup = keychainAccessGroup
        self.apnsEnvironment = apnsEnvironment
        self.logLevel = logLevel
        self.logHandler = logHandler
        self.foregroundPresentation = foregroundPresentation
        self.setsNotificationCenterDelegate = setsNotificationCenterDelegate
        self.registersForRemoteNotifications = registersForRemoteNotifications
        self.eventMaxAge = eventMaxAge
        self.retryPolicy = retryPolicy
        self.requestTimeout = requestTimeout
        self.consentRequired = consentRequired
        self.opensLaunchURL = opensLaunchURL
    }
}
