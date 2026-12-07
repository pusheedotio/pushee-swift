import Foundation
import PusheeCore

/// Settings of the Notification Service Extension helper.
///
/// The app key comes, in this order, from: the value set here, the extension's Info.plist
/// (`PusheeAppKey`), or the App Group the app wrote them to (`PusheeOptions.appGroup`).
/// The device secret and subscriber id always come from the shared Keychain access group.
public struct PusheeServiceConfiguration: Sendable {
    /// App Group shared with the app (Info.plist key `PusheeAppGroup`).
    public var appGroup: String?
    /// Keychain access group shared with the app (Info.plist key `PusheeKeychainAccessGroup`).
    public var keychainAccessGroup: String?
    public var appKey: String?
    /// Timeout of the `received` event request. The extension has about 30 seconds in total (unverified).
    public var eventTimeout: TimeInterval
    /// Timeout of the image download.
    public var imageTimeout: TimeInterval
    /// Images larger than this are not attached.
    public var maxImageBytes: Int
    /// Whether tapping an action button brings the app to the foreground (`UNNotificationActionOptions.foreground`).
    /// The payload has no per-action flag, so this applies to every Pushee action.
    public var actionsOpenApp: Bool
    /// Report `received` from the extension.
    public var reportsReceived: Bool

    public init(
        appGroup: String? = nil,
        keychainAccessGroup: String? = nil,
        appKey: String? = nil,
        eventTimeout: TimeInterval = 5,
        imageTimeout: TimeInterval = 15,
        maxImageBytes: Int = 10 * 1024 * 1024,
        actionsOpenApp: Bool = true,
        reportsReceived: Bool = true
    ) {
        self.appGroup = appGroup
        self.keychainAccessGroup = keychainAccessGroup
        self.appKey = appKey
        self.eventTimeout = eventTimeout
        self.imageTimeout = imageTimeout
        self.maxImageBytes = maxImageBytes
        self.actionsOpenApp = actionsOpenApp
        self.reportsReceived = reportsReceived
    }

    /// Reads `PusheeAppGroup`, `PusheeKeychainAccessGroup`, and `PusheeAppKey` from the extension's
    /// Info.plist.
    public static func fromInfoPlist(_ bundle: Bundle = .main) -> PusheeServiceConfiguration {
        func string(_ key: String) -> String? {
            guard let value = bundle.object(forInfoDictionaryKey: key) as? String, !value.isEmpty else { return nil }
            return value
        }
        return PusheeServiceConfiguration(
            appGroup: string("PusheeAppGroup"),
            keychainAccessGroup: string("PusheeKeychainAccessGroup"),
            appKey: string("PusheeAppKey")
        )
    }

    /// The endpoint, from the explicit values or the App Group.
    func endpoint(shared: PusheeSharedConfiguration?) -> PusheeEndpoint? {
        guard let appKey = appKey ?? shared?.appKey else { return nil }
        return PusheeEndpoint(appKey: appKey, timeout: eventTimeout)
    }
}
