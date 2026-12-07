#if os(iOS)
import Foundation
import Pushee
import SwiftUI

@MainActor
final class ExampleModel: ObservableObject {
    let pushee: Pushee
    @Published var permission: PusheePermissionStatus = .notDetermined
    @Published var subscriberId: String?
    @Published var externalId = ""
    @Published var log: [String] = []
    @Published var lastDeepLink: String?
    private var subscriptions: [PusheeSubscription] = []

    init(pushee: Pushee) {
        self.pushee = pushee

        // Identity verification: when registration reports the device unverified, fetch a fresh hash
        // from YOUR backend (never compute it in the app: the identity secret must stay on the server).
        pushee.identityHashProvider = { externalId in
            try await ExampleBackend.identityHash(for: externalId)
        }

        // Closure listeners (called on the main queue).
        subscriptions.append(pushee.onNotificationReceived { [weak self] notification in
            Task { @MainActor in self?.append("received in foreground: \(notification.title ?? "-")") }
        })
        subscriptions.append(pushee.onError { [weak self] error in
            Task { @MainActor in self?.append("SDK error (for the developer, not the user): \(error)") }
        })

        // async/await listener.
        Task { [weak self] in
            guard let stream = self?.pushee.openedNotifications else { return }
            for await open in stream {
                await MainActor.run {
                    self?.append("opened \(open.notification.id ?? "-") action=\(open.actionId ?? "tap")")
                    // `deep_link` is the customer's own data key, not a Pushee field.
                    self?.lastDeepLink = open.notification.data["deep_link"]
                }
            }
        }
    }

    func refresh() async {
        permission = await pushee.permissionStatus()
        subscriberId = await pushee.subscriberId
    }

    func requestPermission() async {
        do {
            let granted = try await pushee.requestPermission()
            append("permission granted: \(granted)")
        } catch {
            append("permission request failed: \(error)")
        }
        await refresh()
    }

    func login() async {
        let id = externalId.trimmingCharacters(in: .whitespaces)
        guard !id.isEmpty else { return }
        do {
            let hash = try? await ExampleBackend.identityHash(for: id)
            let result = try await pushee.login(externalId: id, identityHash: hash)
            append("logged in as \(result.externalId ?? "-"), verified: \(result.identityVerified)")
        } catch PusheeError.queued {
            append("login queued; the SDK sends it when the device is registered / online")
        } catch {
            append("login failed: \(error)")
        }
    }

    func logout() async {
        do {
            _ = try await pushee.logout()
            _ = try? await pushee.removeTags(["plan"])
            append("logged out")
        } catch {
            append("logout: \(error)")
        }
    }

    func setPlan(_ plan: String) async {
        do {
            let tags = try await pushee.setTags(["plan": .string(plan), "onboarded": true])
            append("tags now: \(tags.keys.sorted().joined(separator: ", "))")
        } catch {
            append("tags: \(error)")
        }
    }

    private func append(_ line: String) {
        log.insert(line, at: 0)
    }
}

/// Stand-in for the app's own authenticated backend.
enum ExampleBackend {
    /// Your server computes lowercase hex HMAC-SHA256(identity secret, external id) for the SIGNED-IN user only.
    static func identityHash(for externalId: String) async throws -> String? {
        // Example: GET https://api.acme.com/me/pushee-identity-hash with the user's session.
        nil
    }
}
#endif
