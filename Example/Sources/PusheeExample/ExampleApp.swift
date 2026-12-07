#if os(iOS)
import Pushee
import SwiftUI

/// SwiftUI app. Copy this folder into an Xcode iOS app target (see ../../README.md).
@main
struct PusheeExampleApp: App {
    // Hands the APNs token to Pushee (no swizzling).
    @UIApplicationDelegateAdaptor(PusheeAppDelegate.self) private var appDelegate
    @StateObject private var model: ExampleModel

    init() {
        // Create Pushee before the first scene: the notification-center delegate must be in place when iOS
        // delivers the tap that launched the app.
        let pushee = Pushee(
            appKey: ExampleConfiguration.appKey,
            options: PusheeOptions(
                appGroup: ExampleConfiguration.appGroup,
                keychainAccessGroup: ExampleConfiguration.keychainAccessGroup,
                logLevel: .info
            )
        )
        _model = StateObject(wrappedValue: ExampleModel(pushee: pushee))
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(model)
        }
    }
}

/// Replace these with your project's values (or read them from Info.plist).
enum ExampleConfiguration {
    static let appKey = "pk_your_app_key"
    /// Must match the App Groups capability of the app AND the extension.
    static let appGroup = "group.com.acme.app.pushee"
    /// `$(AppIdentifierPrefix)com.acme.app.shared`, the Keychain Sharing group of the app AND the extension.
    /// Use the full value with your Team ID prefix.
    static let keychainAccessGroup = "ABCDE12345.com.acme.app.shared"
}
#endif
