import Foundation
import PusheeCore

/// Something the engine wants the app to know about.
enum EngineEvent: Sendable {
    case error(PusheeError)
    case identityVerificationNeeded(externalId: String)
    /// A registration succeeded (in-app messages fetch then when a session start found no subscriber yet).
    case registered
}

struct EngineConfiguration: Sendable {
    var endpoint: PusheeEndpoint?
    var appIdentifier: String?
    var apnsEnvironment: APNsEnvironment
    var retryPolicy: RetryPolicy = .default
    var eventMaxAge: TimeInterval = 6 * 3600
    /// Queued custom events (`trackEvent(name:...)`) older than this are dropped.
    var customEventMaxAge: TimeInterval = 24 * 3600
    /// At most this many custom events are queued; the oldest are dropped beyond it.
    var customEventMaxCount: Int = 500
    /// Contract rule 14: at least one hour after a 402.
    var subscriberLimitPause: TimeInterval = 3600
    /// Retry queued work in the background after a transient failure. Tests turn it off and call `flush()`.
    var automaticBackgroundRetry: Bool = true
    /// Background retries stop after this many consecutive failures until the next trigger
    /// (launch, foreground, network change, API call).
    var maxBackgroundRetries: Int = 12
    /// Privacy consent mode: nothing is sent or stored for sending until `setConsentGiven(true)`.
    var consentRequired: Bool = false
    /// Calls kept in memory while consent is missing.
    var maxDeferredCalls: Int = 200
}

struct EngineDependencies: Sendable {
    var transport: HTTPTransport
    var secureStore: SecureStore
    var keyValueStore: KeyValueStore
    var platform: PusheePlatform
    var deviceInfo: DeviceInfoProvider
    var sleeper: PusheeSleeper = TaskSleeper()
    var clock: PusheeClock = SystemClock()
    var random: PusheeRandom = SystemRandom()
    var logger: PusheeLogger
    var randomBytes: @Sendable (Int) throws -> [UInt8] = { try DeviceSecret.secureRandomBytes($0) }
    var makeDeviceId: @Sendable () -> String = { UUID().uuidString.lowercased() }
}

/// A queued tag change.
enum PendingTagChange: Codable, Equatable, Sendable {
    case set(TagValue)
    case remove

    var value: TagValue? {
        if case let .set(value) = self { return value }
        return nil
    }
}

/// A queued identity call (kept in the Keychain because it can hold an identity hash).
struct PendingIdentity: Codable, Equatable, Sendable {
    let externalId: String?
    let identityHash: String?
}

/// A Live Activity update token as the server should know it.
struct LiveActivityToken: Codable, Equatable, Sendable {
    let activityType: String
    let token: String
}

/// Wanted and sent Live Activity state, persisted in the key-value store. Only differences are sent.
struct LiveActivityState: Codable, Equatable, Sendable {
    /// activity id -> token the server should have.
    var wanted: [String: LiveActivityToken] = [:]
    /// activity id -> token the server confirmed.
    var sent: [String: LiveActivityToken] = [:]
    /// Activity ids to delete on the server.
    var exits: Set<String> = []
    /// activity type -> push-to-start token the server should have.
    var pushToStartWanted: [String: String] = [:]
    /// activity type -> push-to-start token the server confirmed.
    var pushToStartSent: [String: String] = [:]
    /// Activity types whose push-to-start token is to be deleted.
    var pushToStartRemovals: Set<String> = []
    /// The subscriber the `sent` maps belong to.
    var sentSubscriber: String?

    var hasWork: Bool {
        !exits.isEmpty || !pushToStartRemovals.isEmpty
            || wanted.contains { sent[$0.key] != $0.value }
            || pushToStartWanted.contains { pushToStartSent[$0.key] != $0.value }
    }
}

/// All network work of the SDK, serialized in one actor. Independent of UIKit so it runs in `swift test`.
actor PusheeEngine {
    static let pausedUntilKey = "io.pushee.registration_paused_until"
    static let pendingTagsKey = "io.pushee.pending_tags"
    static let liveActivitiesKey = "io.pushee.live_activities"

    let configuration: EngineConfiguration
    let dependencies: EngineDependencies
    private let keychain: PusheeKeychain
    private let eventQueue: EventQueueStore
    private let customEventQueue: CustomEventQueueStore
    /// The last open / click, for attributing custom events. Read and written without the actor (thread-safe store)
    /// so the facade can record a tap before the app's opened listener runs.
    nonisolated let attribution: NotificationAttributionStore
    private let api: PusheeAPIClient?
    private var logger: PusheeLogger { dependencies.logger }

    private(set) var subscriberId: String?
    private(set) var identity: IdentityRequirement?
    private var lastRegistration: (token: String, enabled: Bool)?
    private var registrationTask: Task<RegistrationResult, Error>?
    private var registrationPending = false
    /// The token whose registration failed with 401 / 404 / 422 in this launch: not tried again with the same
    /// token until the next launch (contract: do not retry those unchanged).
    private var rejectedToken: String?
    private var reverificationPending = false
    private var reverifiedThisLaunch = false
    private var loggedLimitThisLaunch = false
    private var backgroundFailures = 0
    private var scheduledFlush: Task<Void, Never>?
    private var scheduledFlushAt: Date?
    /// The end of the last 429's `Retry-After`: no queued work is sent before it, not even on a
    /// foreground or a network change (contract, "do not retry before it").
    private var rateLimitedUntil: Date?
    private var isFlushing = false
    private var flushRequested = false
    private var isSendingCustomEvents = false
    private var identityHashProvider: (@Sendable (String) async throws -> String?)?
    /// The running Live Activity delivery. Deliveries never overlap, so a DELETE and a PUT for the same
    /// activity cannot race each other.
    private var liveActivityDelivery: Task<Void, Error>?
    private var eventHandler: (@Sendable (EngineEvent) -> Void)?
    private var consented: Bool
    /// login / logout / tag calls made while consent is missing, replayed in order once it is given.
    /// Memory only: lost when the app is killed before consent.
    private var deferredCalls: [@Sendable () async -> Void] = []
    /// An APNs token delivered while consent is missing (memory only).
    private var tokenAwaitingConsent: String?

    init(configuration: EngineConfiguration, dependencies: EngineDependencies) {
        self.configuration = configuration
        self.dependencies = dependencies
        self.keychain = PusheeKeychain(store: dependencies.secureStore)
        self.eventQueue = EventQueueStore(store: dependencies.keyValueStore, maxAge: configuration.eventMaxAge)
        self.customEventQueue = CustomEventQueueStore(
            store: dependencies.keyValueStore,
            maxAge: configuration.customEventMaxAge,
            maxCount: configuration.customEventMaxCount
        )
        self.attribution = NotificationAttributionStore(store: dependencies.keyValueStore)
        self.api = configuration.endpoint.map { PusheeAPIClient(endpoint: $0, transport: dependencies.transport) }
        self.subscriberId = keychain.subscriberId
        let consented = PusheeEngine.storedConsent(in: dependencies.secureStore)
        self.consented = consented
        dependencies.logger.redactor.register(configuration.endpoint?.appKey)
        Self.storeSendingBlocked(configuration.consentRequired && !consented, keychain: PusheeKeychain(store: dependencies.secureStore))
    }

    /// Whether the SDK may talk to the server (and store what it would send).
    var sendingAllowed: Bool { !configuration.consentRequired || consented }

    /// The consent decision stored by `setConsentGiven(_:)` (false when none was made).
    static func storedConsent(in store: SecureStore) -> Bool {
        PusheeKeychain(store: store).string(PusheeKeychain.Key.consentGiven) == "true"
    }

    /// Tells the Notification Service Extension (which shares the Keychain) not to send `received`.
    private static func storeSendingBlocked(_ blocked: Bool, keychain: PusheeKeychain) {
        let current = keychain.string(PusheeKeychain.Key.sendingBlocked) == "true"
        guard current != blocked else { return }
        try? keychain.setString(blocked ? "true" : nil, for: PusheeKeychain.Key.sendingBlocked)
    }

    func setEventHandler(_ handler: (@Sendable (EngineEvent) -> Void)?) { eventHandler = handler }

    func setIdentityHashProvider(_ provider: (@Sendable (String) async throws -> String?)?) { identityHashProvider = provider }

    var pushToken: String? { keychain.string(PusheeKeychain.Key.pushToken) }
    var externalId: String? { keychain.string(PusheeKeychain.Key.externalId) }

    // MARK: Lifecycle

    /// At launch: create (and persist) the credentials, register with the stored token if there is one,
    /// then send whatever is queued.
    func start() async {
        guard api != nil else {
            logger.error("Pushee is not configured: set the app key and the app identifier.")
            return
        }
        guard sendingAllowed else {
            logger.info("Waiting for privacy consent (setConsentGiven(true)); nothing is sent or stored until then.")
            return
        }
        do {
            let credentials = try keychain.loadOrCreateCredentials(randomBytes: dependencies.randomBytes, makeDeviceId: dependencies.makeDeviceId)
            logger.redactor.register(credentials.secret)
        } catch {
            logger.error("Could not store the device credentials in the Keychain (\(error)). The device will not register until this works; retrying on the next launch.")
            return
        }
        logger.redactor.register(pushToken)
        if pushToken != nil {
            _ = try? await registerIfNeeded()
        }
        await flush()
    }

    /// The app came to the foreground: re-check the permission (rule 13) and send queued work.
    func refresh() async {
        guard sendingAllowed, !isRateLimited else { return }
        _ = try? await registerIfNeeded()
        await flush()
    }

    // MARK: Tokens and registration

    func setDeviceToken(_ deviceToken: Data) async {
        await setPushToken(PushToken.hex(deviceToken))
    }

    func setPushToken(_ token: String) async {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !token.isEmpty else { return }
        logger.redactor.register(token)
        guard sendingAllowed else {
            tokenAwaitingConsent = token
            logger.debug("Received an APNs token; keeping it in memory until consent is given.")
            return
        }
        storePushToken(token)
        _ = try? await registerIfNeeded(token: token)
    }

    private func storePushToken(_ token: String) {
        if token != pushToken {
            do {
                try keychain.setString(token, for: PusheeKeychain.Key.pushToken)
            } catch {
                logger.warning("Could not store the push token in the Keychain (\(error)); registering with it anyway.")
            }
            logger.info("Received a new APNs token.")
        }
    }

    /// Registers when the token or the permission changed since the last registration of this launch,
    /// or when this launch has not registered yet.
    @discardableResult
    func registerIfNeeded(token explicitToken: String? = nil) async throws -> RegistrationResult? {
        guard sendingAllowed else { return nil }
        if let task = registrationTask { _ = try? await task.value }
        guard let token = explicitToken ?? pushToken else {
            logger.debug("Waiting for an APNs token before registering.")
            return nil
        }
        if token == rejectedToken {
            logger.debug("Not registering again with a token that was rejected in this launch.")
            return nil
        }
        let enabled = await dependencies.platform.authorizationStatus().notificationsEnabled
        if let last = lastRegistration, last.token == token, last.enabled == enabled, subscriberId != nil {
            return nil
        }
        return try await register(token: token)
    }

    /// One registration at a time; parallel callers share the answer.
    func register(token explicitToken: String? = nil) async throws -> RegistrationResult {
        guard sendingAllowed else { throw PusheeError.queued(underlying: .consentMissing) }
        if let task = registrationTask { return try await task.value }
        let task = Task<RegistrationResult, Error> {
            // Cleared inside the task (on the actor) so nothing can observe a finished task as in flight.
            defer { self.registrationTask = nil }
            return try await self.performRegistration(token: explicitToken)
        }
        registrationTask = task
        return try await task.value
    }

    private func performRegistration(token explicitToken: String?) async throws -> RegistrationResult {
        guard let api, let appIdentifier = configuration.appIdentifier, !appIdentifier.isEmpty else {
            throw PusheeError.notConfigured("app key or app identifier")
        }
        let now = dependencies.clock.now
        if let pausedUntil, pausedUntil > now {
            logger.debug("Registration is paused after 402 subscriber_limit_reached.")
            throw PusheeError.registrationPaused(until: pausedUntil)
        }
        guard let token = explicitToken ?? pushToken else { throw PusheeError.notRegistered }

        // Contract rule 2: the credentials must be in the Keychain before the first registration.
        let credentials: DeviceCredentials
        do {
            credentials = try keychain.loadOrCreateCredentials(randomBytes: dependencies.randomBytes, makeDeviceId: dependencies.makeDeviceId)
        } catch {
            logger.error("Could not store the device credentials in the Keychain (\(error)); not registering. Retrying on the next launch.")
            throw error
        }
        logger.redactor.register(credentials.secret)

        let enabled = await dependencies.platform.authorizationStatus().notificationsEnabled
        let info = dependencies.deviceInfo
        let request = RegistrationRequest(
            deviceSecret: credentials.secret,
            platform: "ios",
            appIdentifier: appIdentifier,
            token: token,
            deviceId: credentials.deviceId,
            sdkVersion: PusheeSDK.version,
            apnsEnvironment: configuration.apnsEnvironment,
            notificationsEnabled: enabled,
            timezone: info.timezone,
            language: info.language,
            country: info.country,
            appVersion: info.appVersion,
            osVersion: info.osVersion,
            deviceModel: info.deviceModel
        )

        do {
            let result = try await withRetry(attempts: configuration.retryPolicy.maxImmediateAttempts) {
                try await api.register(request)
            }
            if result.id != subscriberId {
                try? keychain.setString(result.id, for: PusheeKeychain.Key.subscriberId)
            }
            subscriberId = result.id
            identity = result.identity
            lastRegistration = (token, enabled)
            registrationPending = false
            rejectedToken = nil
            pausedUntil = nil
            logger.info(result.created ? "Registered a new device." : "Refreshed the device registration.")
            if !result.identity.verified, externalId != nil, !reverifiedThisLaunch,
               result.identity.required || identityHashProvider != nil {
                reverificationPending = true
            }
            requestFlush()
            emit(.registered)
            return result
        } catch let error as PusheeError {
            switch error {
            case .queued:
                break // consent revoked while the request was waiting for a retry
            case .subscriberLimitReached:
                pausedUntil = now.addingTimeInterval(configuration.subscriberLimitPause)
                if !loggedLimitThisLaunch {
                    loggedLimitThisLaunch = true
                    logger.error("Registration refused: 402 subscriber_limit_reached. The organization's Pushee plan admits no more devices; this device retries in one hour at the earliest. Upgrade the plan or delete devices. Registered devices are not affected.")
                    emit(.error(error))
                }
            case .unauthenticated:
                rejectedToken = token
                logger.error("Registration refused with 401: the app key is wrong or revoked, or this push token is already bound to another device secret (the local secret was lost). A new secret cannot fix the second case; iOS gives a new APNs token only when it rotates it. The SDK keeps its secret and tries again on the next launch.")
                emit(.error(error))
            case .notFound:
                rejectedToken = token
                logger.error("Registration refused with 404: no iOS app with bundle identifier \(appIdentifier) in this Pushee project.")
                emit(.error(error))
            case let .validation(message, fields):
                rejectedToken = token
                logger.error("Registration rejected (422): \(message) [fields: \(fields.keys.sorted().joined(separator: ", "))]")
                emit(.error(error))
            default:
                if error.isTransient {
                    registrationPending = true
                    logger.warning("Registration failed (\(error)); retrying later.")
                    scheduleBackgroundRetry(after: error)
                } else {
                    rejectedToken = token
                    logger.error("Registration failed: \(error)")
                    emit(.error(error))
                }
            }
            throw error
        }
    }

    private var pausedUntil: Date? {
        get {
            guard let data = dependencies.keyValueStore.data(forKey: Self.pausedUntilKey),
                  let seconds = Double(String(decoding: data, as: UTF8.self)) else { return nil }
            return Date(timeIntervalSince1970: seconds)
        }
        set {
            dependencies.keyValueStore.set(newValue.map { Data(String($0.timeIntervalSince1970).utf8) }, forKey: Self.pausedUntilKey)
        }
    }

    // MARK: Identity

    func login(externalId: String, identityHash: String?) async throws -> IdentityResult {
        try PusheeValidation.validateExternalId(externalId)
        let hash = identityHash.flatMap { $0.isEmpty ? nil : $0 }
        if let hash { try PusheeValidation.validateIdentityHash(hash) }
        logger.redactor.register(hash)
        try deferUntilConsent { _ = try? await self.login(externalId: externalId, identityHash: hash) }
        try keychain.setString(externalId, for: PusheeKeychain.Key.externalId)
        try setPendingIdentity(PendingIdentity(externalId: externalId, identityHash: hash))
        return try await deliverIdentity(attempts: configuration.retryPolicy.maxImmediateAttempts)
    }

    func logout() async throws -> IdentityResult {
        try deferUntilConsent { _ = try? await self.logout() }
        try keychain.setString(nil, for: PusheeKeychain.Key.externalId)
        try setPendingIdentity(PendingIdentity(externalId: nil, identityHash: nil))
        return try await deliverIdentity(attempts: configuration.retryPolicy.maxImmediateAttempts)
    }

    private var pendingIdentity: PendingIdentity? {
        guard let data = try? dependencies.secureStore.read(PusheeKeychain.Key.pendingIdentity) else { return nil }
        return try? JSONDecoder().decode(PendingIdentity.self, from: data)
    }

    private func setPendingIdentity(_ value: PendingIdentity?) throws {
        if let value {
            try dependencies.secureStore.write(try JSONEncoder().encode(value), for: PusheeKeychain.Key.pendingIdentity)
        } else {
            try dependencies.secureStore.delete(PusheeKeychain.Key.pendingIdentity)
        }
    }

    private func deliverIdentity(attempts: Int) async throws -> IdentityResult {
        guard let pending = pendingIdentity else { throw PusheeError.invalidArgument("nothing to send") }
        guard subscriberId != nil else {
            kickRegistration()
            throw PusheeError.queued(underlying: .notRegistered)
        }
        do {
            let result = try await deviceRequest(attempts: attempts) { api, subscriber, secret in
                try await api.setIdentity(subscriberId: subscriber, deviceSecret: secret, externalId: pending.externalId, identityHash: pending.identityHash)
            }
            if pendingIdentity == pending { try? setPendingIdentity(nil) }
            identity = identity.map { IdentityRequirement(required: $0.required, verified: result.identityVerified) }
            return result
        } catch let error as PusheeError {
            if let queued = queuedError(for: error) { throw queued }
            if pendingIdentity == pending { try? setPendingIdentity(nil) }
            if error.isIdentityHashRejected {
                logger.warning("The identity hash was rejected (422). Fetch a fresh hash from your backend (the identity secret may have been rotated); not retrying the same request.")
            } else {
                logger.error("Identity call failed: \(error)")
            }
            throw error
        }
    }

    /// Registration said `identity.verified: false` while a user is signed in: fetch a fresh hash once per launch.
    private func reverifyIfNeeded() async {
        guard reverificationPending, !reverifiedThisLaunch, pendingIdentity == nil, let externalId else {
            reverificationPending = false
            return
        }
        reverificationPending = false
        reverifiedThisLaunch = true
        guard let provider = identityHashProvider else {
            logger.warning("Identity verification is required but this device is not verified. Set Pushee.identityHashProvider, or call login(externalId:identityHash:) with a fresh hash from your backend.")
            emit(.identityVerificationNeeded(externalId: externalId))
            return
        }
        do {
            guard let hash = try await provider(externalId), !hash.isEmpty else {
                emit(.identityVerificationNeeded(externalId: externalId))
                return
            }
            _ = try await login(externalId: externalId, identityHash: hash)
            logger.info("Identity verified again after registration reported it unverified.")
        } catch {
            logger.warning("Re-verifying the identity failed: \(error)")
        }
    }

    // MARK: Tags

    func updateTags(_ changes: [String: PendingTagChange]) async throws -> [String: String] {
        guard !changes.isEmpty else { throw PusheeError.invalidArgument("no tags given") }
        guard changes.count <= PusheeValidation.maxTagsPerRequest else {
            throw PusheeError.invalidArgument("at most \(PusheeValidation.maxTagsPerRequest) tags per call")
        }
        for (key, change) in changes {
            try PusheeValidation.validateTagKey(key)
            if let value = change.value { try PusheeValidation.validateTagValue(value) }
        }
        try deferUntilConsent { _ = try? await self.updateTags(changes) }
        var pending = pendingTags
        for (key, change) in changes { pending[key] = change }
        pendingTags = pending
        return try await deliverTags(attempts: configuration.retryPolicy.maxImmediateAttempts)
    }

    private var pendingTags: [String: PendingTagChange] {
        get { dependencies.keyValueStore.decode([String: PendingTagChange].self, forKey: Self.pendingTagsKey) ?? [:] }
        set { dependencies.keyValueStore.encode(newValue.isEmpty ? nil : newValue, forKey: Self.pendingTagsKey) }
    }

    @discardableResult
    private func deliverTags(attempts: Int) async throws -> [String: String] {
        guard subscriberId != nil else {
            kickRegistration()
            throw PusheeError.queued(underlying: .notRegistered)
        }
        var latest: [String: String] = [:]
        while !pendingTags.isEmpty {
            let batchKeys = pendingTags.keys.sorted().prefix(PusheeValidation.maxTagsPerRequest)
            let batch = Dictionary(uniqueKeysWithValues: batchKeys.map { ($0, pendingTags[$0]!) })
            do {
                let result = try await deviceRequest(attempts: attempts) { api, subscriber, secret in
                    try await api.updateTagsResult(subscriberId: subscriber, deviceSecret: secret, tags: batch.mapValues { $0.value })
                }
                latest = result.tags
                if !result.rejectedTags.isEmpty {
                    logger.warning("Tags left out because their value does not fit the type declared for them in the project: \(result.rejectedTags.sorted().joined(separator: ", ")).")
                }
            } catch let error as PusheeError {
                if let queued = queuedError(for: error) { throw queued }
                removePendingTags(batch)
                logger.error("Tag update failed: \(error)")
                throw error
            }
            removePendingTags(batch)
        }
        return latest
    }

    /// Removes the sent changes, keeping any that were changed again while the request ran.
    private func removePendingTags(_ sent: [String: PendingTagChange]) {
        var pending = pendingTags
        for (key, change) in sent where pending[key] == change { pending[key] = nil }
        pendingTags = pending
    }

    // MARK: Live Activities

    func enterLiveActivity(activityId: String, activityType: String, token: String) async throws {
        try PusheeValidation.validateLiveActivityId(activityId)
        try PusheeValidation.validateLiveActivityType(activityType)
        let token = try PusheeValidation.normalizeLiveActivityToken(token)
        try deferUntilConsent { try? await self.enterLiveActivity(activityId: activityId, activityType: activityType, token: token) }
        logger.redactor.register(token)
        let entry = LiveActivityToken(activityType: activityType, token: token)
        updateLiveActivities {
            $0.wanted[activityId] = entry
            $0.exits.remove(activityId)
        }
        try await deliverLiveActivitiesIfNeeded()
    }

    func exitLiveActivity(activityId: String) async throws {
        try PusheeValidation.validateLiveActivityId(activityId)
        try deferUntilConsent { try? await self.exitLiveActivity(activityId: activityId) }
        updateLiveActivities {
            let neverSent = $0.wanted[activityId] != nil && $0.sent[activityId] == nil
            $0.wanted[activityId] = nil
            // A token that never reached the server needs no DELETE; anything else (sent, or unknown here) does.
            if !neverSent { $0.exits.insert(activityId) }
        }
        try await deliverLiveActivitiesIfNeeded()
    }

    func setPushToStartToken(_ token: String, activityType: String) async throws {
        try PusheeValidation.validateLiveActivityType(activityType)
        let token = try PusheeValidation.normalizeLiveActivityToken(token)
        try deferUntilConsent { try? await self.setPushToStartToken(token, activityType: activityType) }
        logger.redactor.register(token)
        updateLiveActivities {
            $0.pushToStartWanted[activityType] = token
            $0.pushToStartRemovals.remove(activityType)
        }
        try await deliverLiveActivitiesIfNeeded()
    }

    func removePushToStartToken(activityType: String) async throws {
        try PusheeValidation.validateLiveActivityType(activityType)
        try deferUntilConsent { try? await self.removePushToStartToken(activityType: activityType) }
        updateLiveActivities {
            let neverSent = $0.pushToStartWanted[activityType] != nil && $0.pushToStartSent[activityType] == nil
            $0.pushToStartWanted[activityType] = nil
            if !neverSent { $0.pushToStartRemovals.insert(activityType) }
        }
        try await deliverLiveActivitiesIfNeeded()
    }

    var liveActivities: LiveActivityState {
        get { dependencies.keyValueStore.decode(LiveActivityState.self, forKey: Self.liveActivitiesKey) ?? LiveActivityState() }
        set { dependencies.keyValueStore.encode(newValue == LiveActivityState() ? nil : newValue, forKey: Self.liveActivitiesKey) }
    }

    private func updateLiveActivities(_ change: (inout LiveActivityState) -> Void) {
        var state = liveActivities
        change(&state)
        liveActivities = state
    }

    /// Something to send: a difference between wanted and sent, or tokens that the current subscriber has not
    /// received yet (the subscriber id changed since they were sent).
    var liveActivitiesNeedDelivery: Bool {
        let state = liveActivities
        if state.hasWork { return true }
        guard let subscriberId, state.sentSubscriber != subscriberId else { return false }
        return !state.wanted.isEmpty || !state.pushToStartWanted.isEmpty
    }

    /// Sends pending Live Activity changes, one delivery at a time. Changes made while a delivery runs are
    /// picked up by it (it loops until nothing is left) or by the next one.
    private func deliverLiveActivitiesIfNeeded(attempts: Int? = nil) async throws {
        while let running = liveActivityDelivery { _ = try? await running.value }
        guard liveActivitiesNeedDelivery else { return }
        let attempts = attempts ?? configuration.retryPolicy.maxImmediateAttempts
        let task = Task<Void, Error> {
            defer { self.liveActivityDelivery = nil }
            try await self.deliverLiveActivities(attempts: attempts)
        }
        liveActivityDelivery = task
        try await task.value
    }

    /// Sends the differences between wanted and sent state: deletions first, then new or changed tokens.
    /// Transient failures stop it (the rest stays queued); other failures drop that one change and are rethrown
    /// at the end.
    private func deliverLiveActivities(attempts: Int) async throws {
        guard let subscriber = subscriberId else {
            kickRegistration()
            throw PusheeError.queued(underlying: .notRegistered)
        }
        if liveActivities.sentSubscriber != subscriber {
            // A different subscriber knows none of the tokens sent before.
            updateLiveActivities {
                $0.sent = [:]
                $0.pushToStartSent = [:]
                $0.sentSubscriber = subscriber
            }
        }
        var firstError: PusheeError?
        /// Transient: rethrow as queued and keep the change. Otherwise: drop the change (no loop on 422 / 401).
        func failed(_ error: PusheeError, _ what: String, drop: (inout LiveActivityState) -> Void) throws {
            if let queued = queuedError(for: error) { throw queued }
            updateLiveActivities(drop)
            logger.error("Live Activity \(what) failed: \(error)")
            if firstError == nil { firstError = error }
        }

        var rounds = 0
        while liveActivities.hasWork, rounds < 3 {
            rounds += 1
            let state = liveActivities
            for id in state.exits.sorted() {
                do {
                    try await deviceRequest(attempts: attempts) { api, subscriber, secret in
                        try await api.removeLiveActivity(subscriberId: subscriber, deviceSecret: secret, activityId: id)
                    }
                    updateLiveActivities { $0.exits.remove(id); $0.sent[id] = nil }
                } catch let error as PusheeError {
                    try failed(error, "exit") { $0.exits.remove(id) }
                }
            }
            for type in state.pushToStartRemovals.sorted() {
                do {
                    try await deviceRequest(attempts: attempts) { api, subscriber, secret in
                        try await api.removePushToStartToken(subscriberId: subscriber, deviceSecret: secret, activityType: type)
                    }
                    updateLiveActivities { $0.pushToStartRemovals.remove(type); $0.pushToStartSent[type] = nil }
                } catch let error as PusheeError {
                    try failed(error, "push-to-start removal") { $0.pushToStartRemovals.remove(type) }
                }
            }
            for (id, entry) in state.wanted.sorted(by: { $0.key < $1.key }) where state.sent[id] != entry {
                do {
                    try await deviceRequest(attempts: attempts) { api, subscriber, secret in
                        try await api.registerLiveActivity(subscriberId: subscriber, deviceSecret: secret, activityId: id, activityType: entry.activityType, token: entry.token)
                    }
                    updateLiveActivities {
                        $0.sent[id] = entry
                        // Exited while the request ran: the server has it now, so delete it again.
                        if $0.wanted[id] == nil { $0.exits.insert(id) }
                    }
                } catch let error as PusheeError {
                    try failed(error, "token") { if $0.wanted[id] == entry { $0.wanted[id] = nil } }
                }
            }
            for (type, token) in state.pushToStartWanted.sorted(by: { $0.key < $1.key }) where state.pushToStartSent[type] != token {
                do {
                    try await deviceRequest(attempts: attempts) { api, subscriber, secret in
                        try await api.setPushToStartToken(subscriberId: subscriber, deviceSecret: secret, activityType: type, token: token)
                    }
                    updateLiveActivities {
                        $0.pushToStartSent[type] = token
                        if $0.pushToStartWanted[type] == nil { $0.pushToStartRemovals.insert(type) }
                    }
                } catch let error as PusheeError {
                    try failed(error, "push-to-start token") { if $0.pushToStartWanted[type] == token { $0.pushToStartWanted[type] = nil } }
                }
            }
        }
        if let firstError { throw firstError }
    }

    // MARK: Events

    func track(_ type: PusheeEventType, notificationId: String, action: String?) async {
        guard sendingAllowed else {
            // Dropped, not kept: events only matter close to the push.
            logger.debug("No privacy consent; dropping a \(type.rawValue) event.")
            return
        }
        guard !notificationId.isEmpty, notificationId.count <= 64 else { return }
        let action = action.flatMap { $0.isEmpty ? nil : String($0.prefix(64)) }
        if type == .clicked || type == .opened { recordOpen(notificationId: notificationId) }
        let event = PendingEvent(notificationId: notificationId, type: type, action: action, createdAt: dependencies.clock.now)
        eventQueue.append(event, now: dependencies.clock.now)
        do {
            try await deliverEvents(attempts: configuration.retryPolicy.maxImmediateAttempts)
        } catch {
            logger.debug("Event queued: \(error)")
        }
    }

    var queuedEvents: [PendingEvent] { eventQueue.load(now: dependencies.clock.now) }

    private func deliverEvents(attempts: Int) async throws {
        let now = dependencies.clock.now
        let events = eventQueue.load(now: now)
        eventQueue.save(events) // drops expired ones
        guard !events.isEmpty else { return }
        guard subscriberId != nil else {
            kickRegistration()
            throw PusheeError.queued(underlying: .notRegistered)
        }
        for event in events {
            do {
                try await deviceRequest(attempts: attempts) { api, subscriber, secret in
                    try await api.sendEvent(subscriberId: subscriber, deviceSecret: secret, notificationId: event.notificationId, type: event.type, action: event.action)
                }
                eventQueue.remove([event], now: dependencies.clock.now)
            } catch let error as PusheeError {
                if let queued = queuedError(for: error) { throw queued }
                // 401 after one re-registration, 422, other 4xx: drop it, do not loop.
                logger.warning("Dropping a \(event.type.rawValue) event: \(error)")
                eventQueue.remove([event], now: dependencies.clock.now)
            }
        }
    }

    // MARK: Custom events

    /// Remembers the notification the app was opened from (for 24 hours) so custom events carry its id.
    nonisolated func recordOpen(notificationId: String) {
        attribution.recordOpen(notificationId: notificationId, at: dependencies.clock.now)
    }

    /// Validates locally (invalid events are rejected here, never queued), queues, and sends what is queued.
    /// Delivery failures are not thrown: the event stays queued (offline, 5xx, 429, not registered yet) or is
    /// dropped (422, 401 after one re-registration).
    func trackCustomEvent(name: String, properties: [String: PusheeEventProperty]?, value: Double?) async throws {
        try PusheeValidation.validateEventName(name)
        if let properties { try PusheeValidation.validateEventProperties(properties) }
        if let value { try PusheeValidation.validateEventValue(value) }
        guard sendingAllowed else {
            // Dropped like delivery events: nothing is stored for sending without consent.
            logger.debug("No privacy consent; dropping a custom event.")
            return
        }
        let now = dependencies.clock.now
        let event = PendingCustomEvent(
            name: name,
            properties: properties.flatMap { $0.isEmpty ? nil : $0 },
            value: value,
            notificationId: attribution.notificationId(now: now),
            createdAt: now
        )
        customEventQueue.append(event, now: now)
        do {
            try await deliverCustomEvents(attempts: configuration.retryPolicy.maxImmediateAttempts)
        } catch {
            logger.debug("Custom event queued: \(error)")
        }
    }

    var queuedCustomEvents: [PendingCustomEvent] { customEventQueue.load(now: dependencies.clock.now) }

    /// Sends the queue in batches of at most 50. Only one sender at a time (the actor is reentrant while a
    /// request runs); a caller that finds one running leaves its event to it, which re-reads the queue per batch.
    private func deliverCustomEvents(attempts: Int) async throws {
        let events = customEventQueue.load(now: dependencies.clock.now)
        customEventQueue.save(events) // drops expired ones
        guard !events.isEmpty, !isSendingCustomEvents else { return }
        guard subscriberId != nil else {
            kickRegistration()
            throw PusheeError.queued(underlying: .notRegistered)
        }
        isSendingCustomEvents = true
        defer { isSendingCustomEvents = false }
        while true {
            let batch = Array(customEventQueue.load(now: dependencies.clock.now).prefix(PusheeValidation.maxCustomEventsPerRequest))
            guard !batch.isEmpty else { return }
            do {
                _ = try await deviceRequest(attempts: attempts) { api, subscriber, secret in
                    try await api.sendCustomEvents(subscriberId: subscriber, deviceSecret: secret, events: batch)
                }
            } catch let error as PusheeError {
                if let queued = queuedError(for: error) { throw queued }
                // 422 (nothing of the batch was stored), 401 after one re-registration, other 4xx: drop, do not loop.
                logger.warning("Dropping \(batch.count) custom event(s): \(error)")
            }
            customEventQueue.remove(batch, now: dependencies.clock.now)
        }
    }

    // MARK: In-app messages

    /// `GET .../in-app-messages` with the device's language, through the device-request rules (retries,
    /// one re-registration on 401). Returns the answer and the subscriber it is for.
    func fetchInAppMessages(etag: String?) async throws -> (fetch: InAppMessagesFetch, subscriberId: String) {
        let language = dependencies.deviceInfo.language
        return try await deviceRequest(attempts: configuration.retryPolicy.maxImmediateAttempts) { api, subscriber, secret in
            (try await api.fetchInAppMessages(subscriberId: subscriber, deviceSecret: secret, language: language, etag: etag), subscriber)
        }
    }

    /// Reports an in-app message event. Retried like other device requests, then dropped (an event that
    /// cannot be delivered only leaves a counter short).
    func sendInAppMessageEvent(messageId: String, type: PusheeInAppEventType, buttonId: String?) async {
        guard sendingAllowed else {
            // Dropped like delivery events: nothing is sent without consent.
            logger.debug("No privacy consent; dropping an in-app \(type.rawValue) event.")
            return
        }
        guard subscriberId != nil else {
            logger.debug("Dropping an in-app \(type.rawValue) event: the device is not registered yet.")
            return
        }
        do {
            try await deviceRequest(attempts: configuration.retryPolicy.maxImmediateAttempts) { api, subscriber, secret in
                try await api.sendInAppMessageEvent(subscriberId: subscriber, deviceSecret: secret, messageId: messageId, type: type, buttonId: buttonId)
            }
        } catch {
            logger.warning("Dropping an in-app \(type.rawValue) event: \(error)")
        }
    }

    // MARK: Flushing queued work

    /// Sends everything that is queued: registration, identity, tags, Live Activities, events. Safe to call any time.
    func flush() async {
        guard !isRateLimited else {
            logger.debug("Rate limited (Retry-After); sending queued work later.")
            return
        }
        if isFlushing {
            flushRequested = true
            return
        }
        isFlushing = true
        defer { isFlushing = false }
        repeat {
            flushRequested = false
            guard await flushOnce() else { return }
        } while flushRequested
    }

    /// Returns false when a transient failure stopped it (a retry is scheduled).
    private func flushOnce() async -> Bool {
        guard api != nil, sendingAllowed else { return true }
        if subscriberId == nil || registrationPending {
            guard let token = pushToken, token != rejectedToken else { return true }
            do {
                _ = try await register()
            } catch let error as PusheeError where error.isTransient {
                scheduleBackgroundRetry(after: error)
                return false
            } catch {
                return true
            }
        }
        guard subscriberId != nil else { return true }
        do {
            await reverifyIfNeeded()
            if pendingIdentity != nil {
                do { _ = try await deliverIdentity(attempts: 1) } catch PusheeError.queued { throw PusheeError.queued(underlying: .network) } catch {}
            }
            if !pendingTags.isEmpty {
                do { try await deliverTags(attempts: 1) } catch PusheeError.queued { throw PusheeError.queued(underlying: .network) } catch {}
            }
            if liveActivitiesNeedDelivery {
                do { try await deliverLiveActivitiesIfNeeded(attempts: 1) } catch PusheeError.queued { throw PusheeError.queued(underlying: .network) } catch {}
            }
            try await deliverEvents(attempts: 1)
            try await deliverCustomEvents(attempts: 1)
            backgroundFailures = 0
            return true
        } catch {
            return false
        }
    }

    // MARK: Inbox (Message Center)

    /// Runs an inbox request: retried like the other device calls (network, 5xx, 429 with backoff; 401
    /// re-registers once), but never queued. Reads and changes of the inbox only make sense online, so a
    /// failure is thrown as it is.
    func inboxRequest<T: Sendable>(_ operation: @escaping @Sendable (PusheeAPIClient, String, String) async throws -> T) async throws -> T {
        guard subscriberId != nil else {
            kickRegistration()
            throw PusheeError.notRegistered
        }
        return try await deviceRequest(attempts: configuration.retryPolicy.maxImmediateAttempts, operation)
    }

    // MARK: Device requests, retries, scheduling

    /// Runs an identity / tags / Live Activity / events request. On 401: re-register once with the same token and secret
    /// (that reactivates a deactivated device), then retry once. Still 401: give up.
    private func deviceRequest<T: Sendable>(
        attempts: Int,
        _ operation: @escaping @Sendable (PusheeAPIClient, String, String) async throws -> T
    ) async throws -> T {
        guard let api else { throw PusheeError.notConfigured("app key") }
        guard let subscriber = subscriberId, let credentials = try keychain.credentials() else {
            throw PusheeError.notRegistered
        }
        do {
            return try await withRetry(attempts: attempts) { try await operation(api, subscriber, credentials.secret) }
        } catch PusheeError.unauthenticated {
            logger.warning("Device request answered 401; registering again once with the same token and secret.")
            lastRegistration = nil
            _ = try await register()
            guard let refreshed = subscriberId else { throw PusheeError.notRegistered }
            do {
                return try await withRetry(attempts: attempts) { try await operation(api, refreshed, credentials.secret) }
            } catch PusheeError.unauthenticated {
                logger.error("Device request still answered 401 after registering again; giving up on it.")
                emit(.error(.unauthenticated))
                throw PusheeError.unauthenticated
            }
        }
    }

    /// Retries network errors, timeouts, 5xx and 429 with exponential backoff and jitter.
    private func withRetry<T>(attempts: Int, _ operation: () async throws -> T) async throws -> T {
        var attempt = 0
        while true {
            guard sendingAllowed else { throw PusheeError.queued(underlying: .consentMissing) }
            do {
                return try await operation()
            } catch let error as PusheeError where error.isTransient {
                if case let .rateLimited(retryAfter?) = error {
                    let until = dependencies.clock.now.addingTimeInterval(retryAfter)
                    if rateLimitedUntil.map({ $0 < until }) ?? true { rateLimitedUntil = until }
                }
                attempt += 1
                if attempt >= attempts { throw error }
                let policy = configuration.retryPolicy
                let delay: TimeInterval
                if case let .rateLimited(retryAfter) = error {
                    delay = policy.delay(forRateLimitRetryAfter: retryAfter, attempt: attempt - 1, random: dependencies.random.next())
                    if delay > policy.maxInlineWait { throw error }
                } else {
                    delay = policy.delay(forAttempt: attempt - 1, random: dependencies.random.next())
                }
                logger.debug("Retrying in \(String(format: "%.1f", delay)) s after: \(error)")
                do {
                    try await dependencies.sleeper.sleep(seconds: delay)
                } catch {
                    throw PusheeError.network(code: URLError.cancelled.rawValue)
                }
            }
        }
    }

    private func queuedError(for error: PusheeError) -> PusheeError? {
        switch error {
        case .queued: return error
        case .network:
            scheduleBackgroundRetry(after: error)
            return .queued(underlying: .network)
        case .server:
            scheduleBackgroundRetry(after: error)
            return .queued(underlying: .server)
        case .rateLimited:
            scheduleBackgroundRetry(after: error)
            return .queued(underlying: .rateLimited)
        case .notRegistered, .registrationPaused:
            return .queued(underlying: .notRegistered)
        default:
            return nil
        }
    }

    /// Registration is needed before queued work can go out; start it without waiting.
    private func kickRegistration() {
        guard pushToken != nil, registrationTask == nil else { return }
        requestFlush()
    }

    private func requestFlush() {
        guard configuration.automaticBackgroundRetry, sendingAllowed else { return }
        Task { await self.flush() }
    }

    private func scheduleBackgroundRetry(after error: PusheeError) {
        guard configuration.automaticBackgroundRetry, sendingAllowed else { return }
        guard backgroundFailures < configuration.maxBackgroundRetries else {
            logger.warning("Giving up background retries until the next launch, foreground or network change.")
            return
        }
        let policy = configuration.retryPolicy
        var delay = policy.delay(forAttempt: backgroundFailures, random: dependencies.random.next())
        var rateLimited = false
        if case let .rateLimited(retryAfter) = error {
            delay = policy.delay(forRateLimitRetryAfter: retryAfter, attempt: backgroundFailures, random: dependencies.random.next())
            rateLimited = true
        }
        backgroundFailures += 1
        let fireAt = dependencies.clock.now.addingTimeInterval(delay)
        // An earlier flush scheduled before this 429 would only be refused: this one replaces it.
        if !rateLimited, let existing = scheduledFlushAt, existing <= fireAt, scheduledFlush != nil { return }
        scheduledFlush?.cancel()
        scheduledFlushAt = fireAt
        let sleeper = dependencies.sleeper
        scheduledFlush = Task { [weak self] in
            do { try await sleeper.sleep(seconds: delay) } catch { return }
            await self?.runScheduledFlush()
        }
    }

    private func runScheduledFlush() async {
        scheduledFlush = nil
        scheduledFlushAt = nil
        // Scheduled at least `Retry-After` after the last 429 (see scheduleBackgroundRetry).
        rateLimitedUntil = nil
        await flush()
    }

    // MARK: Privacy consent

    /// Stores the consent decision. Giving it stores the credentials, replays the calls made meanwhile and
    /// registers; revoking it stops every further request. The device secret is kept, so consent given
    /// again resumes as the same device (a new secret for a known token would be locked out, contract rule 3).
    func setConsentGiven(_ given: Bool) async {
        try? keychain.setString(given ? "true" : "false", for: PusheeKeychain.Key.consentGiven)
        let was = consented
        consented = given
        Self.storeSendingBlocked(configuration.consentRequired && !given, keychain: keychain)
        guard configuration.consentRequired, given != was else { return }
        guard given else {
            scheduledFlush?.cancel()
            scheduledFlush = nil
            scheduledFlushAt = nil
            logger.info("Privacy consent revoked; Pushee sends nothing from now on.")
            return
        }
        logger.info("Privacy consent given; registering.")
        if let token = tokenAwaitingConsent {
            tokenAwaitingConsent = nil
            storePushToken(token)
        }
        // Credentials first (contract rule 2), then the calls made meanwhile, then registration.
        if api != nil {
            do {
                _ = try keychain.loadOrCreateCredentials(randomBytes: dependencies.randomBytes, makeDeviceId: dependencies.makeDeviceId)
            } catch {
                logger.error("Could not store the device credentials in the Keychain (\(error)).")
            }
        }
        let calls = deferredCalls
        deferredCalls = []
        for call in calls where sendingAllowed { await call() }
        await start()
    }

    /// Keeps `call` for later when consent is missing and throws `.queued(.consentMissing)`.
    private func deferUntilConsent(_ call: @escaping @Sendable () async -> Void) throws {
        guard !sendingAllowed else { return }
        deferredCalls.append(call)
        if deferredCalls.count > configuration.maxDeferredCalls { deferredCalls.removeFirst() }
        logger.debug("No privacy consent yet; keeping the call until consent is given.")
        throw PusheeError.queued(underlying: .consentMissing)
    }

    private var isRateLimited: Bool {
        guard let until = rateLimitedUntil else { return false }
        return dependencies.clock.now < until
    }

    /// Resets the background retry budget (foreground, network back).
    func resetBackoff() {
        backgroundFailures = 0
    }

    private func emit(_ event: EngineEvent) {
        eventHandler?(event)
    }
}
