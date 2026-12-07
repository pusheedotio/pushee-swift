import Foundation
import PusheeCore

/// The cached list of `GET .../in-app-messages`: survives restarts so messages show offline.
struct InAppCache: Codable, Equatable, Sendable {
    /// The subscriber the list was fetched for. A list of another subscriber is not used.
    var subscriberId: String?
    var etag: String?
    /// The raw response body.
    var body: Data
}

/// In-app state in the non-secret key-value store (UserDefaults): the cached list, per-message state and the
/// session counter. Nothing here is secret: message texts and ids, counts and dates.
struct InAppStorage: Sendable {
    static let cacheKey = "io.pushee.iam.cache"
    static let stateKey = "io.pushee.iam.state"
    static let sessionKey = "io.pushee.iam.session"
    /// Per-message states kept at most (the most recently shown win).
    static let maxStates = 200

    let store: KeyValueStore

    var cache: InAppCache? {
        get { store.decode(InAppCache.self, forKey: Self.cacheKey) }
        nonmutating set { store.encode(newValue, forKey: Self.cacheKey) }
    }

    var states: [String: InAppMessageState] {
        get { store.decode([String: InAppMessageState].self, forKey: Self.stateKey) ?? [:] }
        nonmutating set {
            var states = newValue
            if states.count > Self.maxStates {
                let keep = states.sorted { ($0.value.lastShownAt ?? .distantPast) > ($1.value.lastShownAt ?? .distantPast) }
                    .prefix(Self.maxStates)
                states = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
            }
            store.encode(states.isEmpty ? nil : states, forKey: Self.stateKey)
        }
    }

    /// The number of the current session; increases by one at every session start, across restarts.
    var session: Int {
        get { store.decode(Int.self, forKey: Self.sessionKey) ?? 0 }
        nonmutating set { store.encode(newValue, forKey: Self.sessionKey) }
    }

    /// Counts an impression: shown count + 1, last shown = now, shown in this session.
    func recordImpression(of messageId: String, at now: Date, session: Int) {
        var all = states
        var state = all[messageId] ?? InAppMessageState()
        state.shownCount += 1
        state.lastShownAt = now
        state.lastSession = session
        all[messageId] = state
        states = all
    }
}
