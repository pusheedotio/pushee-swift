import Foundation
import PusheeCore
#if canImport(UserNotifications)
import UserNotifications
#endif
#if canImport(UIKit)
import UIKit
#endif

/// The notification permission as iOS reports it.
public enum PusheePermissionStatus: String, Sendable {
    case notDetermined
    case denied
    case authorized
    case provisional
    case ephemeral

    /// Contract rule 13: true for authorized, provisional and ephemeral.
    public var notificationsEnabled: Bool {
        switch self {
        case .authorized, .provisional, .ephemeral: return true
        case .denied, .notDetermined: return false
        }
    }
}

/// What to ask for in `requestPermission()`.
public struct PusheeAuthorizationOptions: OptionSet, Sendable {
    public let rawValue: Int
    public init(rawValue: Int) { self.rawValue = rawValue }

    public static let alert = PusheeAuthorizationOptions(rawValue: 1 << 0)
    public static let sound = PusheeAuthorizationOptions(rawValue: 1 << 1)
    public static let badge = PusheeAuthorizationOptions(rawValue: 1 << 2)
    /// Provisional (quiet) authorization, no prompt.
    public static let provisional = PusheeAuthorizationOptions(rawValue: 1 << 3)

    public static let `default`: PusheeAuthorizationOptions = [.alert, .sound, .badge]
}

/// The OS calls the SDK needs. Replaced in tests; the real one uses UNUserNotificationCenter and UIApplication.
protocol PusheePlatform: Sendable {
    func authorizationStatus() async -> PusheePermissionStatus
    func requestAuthorization(_ options: PusheeAuthorizationOptions) async throws -> Bool
    func registerForRemoteNotifications() async
}

/// Timezone, language, country, app version, OS version and device model reported at registration.
protocol DeviceInfoProvider: Sendable {
    var timezone: String? { get }
    var language: String? { get }
    var country: String? { get }
    var appVersion: String? { get }
    var osVersion: String? { get }
    var deviceModel: String? { get }
}

extension DeviceInfoProvider {
    var appVersion: String? { nil }
    var osVersion: String? { nil }
    var deviceModel: String? { nil }
}

struct SystemDeviceInfo: DeviceInfoProvider {
    var timezone: String? { TimeZone.current.identifier }

    var language: String? { Locale.preferredLanguages.first }

    var country: String? {
        let code: String?
        if #available(iOS 16, macOS 13, *) {
            code = Locale.current.region?.identifier
        } else {
            code = Locale.current.regionCode
        }
        guard let code, code.count == 2, code.allSatisfy({ $0.isLetter }) else { return nil }
        return code.uppercased()
    }

    var appVersion: String? { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String }

    /// Same value as `UIDevice.systemVersion` (e.g. `17.4.1`), without needing the main actor.
    var osVersion: String? {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return version.patchVersion > 0
            ? "\(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
            : "\(version.majorVersion).\(version.minorVersion)"
    }

    /// The machine identifier, e.g. `iPhone15,2` (the simulator reports the simulated device's).
    var deviceModel: String? {
        if let simulated = ProcessInfo.processInfo.environment["SIMULATOR_MODEL_IDENTIFIER"], !simulated.isEmpty {
            return simulated
        }
        var systemInfo = utsname()
        uname(&systemInfo)
        let machine = withUnsafeBytes(of: &systemInfo.machine) { raw in
            String(decoding: raw.prefix(while: { $0 != 0 }), as: UTF8.self)
        }
        return machine.isEmpty ? nil : machine
    }
}

/// Used where there is no UIKit (the macOS test host). Never touches UNUserNotificationCenter, which
/// crashes in a process without an app bundle.
struct InertPlatform: PusheePlatform {
    func authorizationStatus() async -> PusheePermissionStatus { .notDetermined }
    func requestAuthorization(_ options: PusheeAuthorizationOptions) async throws -> Bool { false }
    func registerForRemoteNotifications() async {}
}

#if canImport(UIKit) && canImport(UserNotifications) && os(iOS)
struct UIKitPlatform: PusheePlatform {
    func authorizationStatus() async -> PusheePermissionStatus {
        let settings = await UNUserNotificationCenter.current().notificationSettings()
        switch settings.authorizationStatus {
        case .authorized: return .authorized
        case .provisional: return .provisional
        case .ephemeral: return .ephemeral
        case .denied: return .denied
        case .notDetermined: return .notDetermined
        @unknown default: return .notDetermined
        }
    }

    func requestAuthorization(_ options: PusheeAuthorizationOptions) async throws -> Bool {
        var unOptions: UNAuthorizationOptions = []
        if options.contains(.alert) { unOptions.insert(.alert) }
        if options.contains(.sound) { unOptions.insert(.sound) }
        if options.contains(.badge) { unOptions.insert(.badge) }
        if options.contains(.provisional) { unOptions.insert(.provisional) }
        return try await UNUserNotificationCenter.current().requestAuthorization(options: unOptions)
    }

    func registerForRemoteNotifications() async {
        await MainActor.run { UIApplication.shared.registerForRemoteNotifications() }
    }
}
#endif
