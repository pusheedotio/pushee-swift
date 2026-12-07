#if !os(iOS)
import Foundation
import PusheeCore

/// macOS: a command-line check of the SDK's HTTP client against Pushee.
///
///     PUSHEE_APP_KEY=pk_... swift run PusheeExample
///
/// Pings the app key. With `--register-test-device` and `PUSHEE_APP_IDENTIFIER` it also registers a
/// RANDOM fake APNs token (a real subscriber row that APNs will later reject as BadDeviceToken): use it only
/// against a development project.
@main
struct PusheeExampleCommandLine {
    static func main() async {
        let environment = ProcessInfo.processInfo.environment
        guard let appKey = environment["PUSHEE_APP_KEY"] else {
            print("Set PUSHEE_APP_KEY. The iOS example app is in Sources/PusheeExample (see README.md).")
            exit(2)
        }
        let client = PusheeAPIClient(endpoint: PusheeEndpoint(appKey: appKey, timeout: 15), transport: URLSessionTransport(timeout: 15))
        do {
            let project = try await client.ping()
            print("ping ok, project \(project)")
        } catch {
            print("ping failed: \(error)")
            exit(1)
        }
        guard CommandLine.arguments.contains("--register-test-device") else { return }
        guard let appIdentifier = environment["PUSHEE_APP_IDENTIFIER"] else {
            print("Set PUSHEE_APP_IDENTIFIER (the iOS bundle id registered in the project).")
            exit(2)
        }
        do {
            let secret = try DeviceSecret.generate()
            let token = PushToken.hex(Data(try DeviceSecret.secureRandomBytes(32)))
            let request = RegistrationRequest(
                deviceSecret: secret,
                appIdentifier: appIdentifier,
                token: token,
                deviceId: UUID().uuidString.lowercased(),
                apnsEnvironment: .sandbox,
                notificationsEnabled: false,
                timezone: TimeZone.current.identifier,
                language: Locale.preferredLanguages.first
            )
            let first = try await client.register(request)
            let again = try await client.register(request)
            print("registered \(first.id) (created: \(first.created)); repeated: \(again.id) (created: \(again.created))")
            let tags = try await client.updateTags(subscriberId: first.id, deviceSecret: secret, tags: ["example": .string("cli")])
            print("tags: \(tags)")
            try await client.sendEvent(subscriberId: first.id, deviceSecret: secret, notificationId: "01ARZ3NDEKTSV4RRFFQ69G5FAV", type: .received, action: nil)
            print("event accepted (unknown notification ids are a 204 too)")
        } catch {
            print("failed: \(error)")
            exit(1)
        }
    }
}
#endif
