#if canImport(ActivityKit) && os(iOS)
import ActivityKit
import Foundation

/// ActivityKit glue: follows activities and their tokens and keeps Pushee up to date. Available as
/// `pushee.liveActivities`.
///
/// The activity type sent to Pushee is the Swift name of the attributes type, `String(describing: A.self)`;
/// it must match `^[A-Za-z_][A-Za-z0-9_.]{0,127}$` (so no generic attributes types).
public final class PusheeLiveActivityManager: @unchecked Sendable {
    private struct Observation {
        /// `Activity.id` of the observed activity, so a second `enter` for the same activity is a no-op.
        let systemId: String
        let tasks: [Task<Void, Never>]
    }

    private let engine: PusheeEngine
    private let logger: PusheeLogger
    private let lock = NSLock()
    /// Pushee activity id -> observation.
    private var observations: [String: Observation] = [:]
    /// Activity type -> push-to-start / activity observers.
    private var typeObservers: [String: [Task<Void, Never>]] = [:]

    init(engine: PusheeEngine, logger: PusheeLogger) {
        self.engine = engine
        self.logger = logger
    }

    deinit {
        for observation in observations.values { observation.tasks.forEach { $0.cancel() } }
        for tasks in typeObservers.values { tasks.forEach { $0.cancel() } }
    }

    // MARK: Activities

    /// Registers `activity` with Pushee under `activityId` (your id for it, `^[A-Za-z0-9._:-]{1,128}$`):
    /// sends its update token now and whenever it changes, and removes it from Pushee when the activity ends
    /// or is dismissed. Call it right after `Activity.request(..., pushType: .token)`.
    @available(iOS 16.1, *)
    public func enter<A: ActivityAttributes>(activityId: String, activity: Activity<A>) {
        let activityType = String(describing: A.self)
        let systemId = activity.id
        let engine = self.engine
        let logger = self.logger
        let start: () -> [Task<Void, Never>] = {
            let tokens = Task {
                if let token = activity.pushToken {
                    await Self.enter(engine, logger, activityId: activityId, activityType: activityType, token: token)
                }
                for await token in activity.pushTokenUpdates {
                    await Self.enter(engine, logger, activityId: activityId, activityType: activityType, token: token)
                }
            }
            let states = Task { [weak self] in
                if Self.isOver(activity.activityState) {
                    await self?.finished(activityId: activityId, systemId: systemId)
                    return
                }
                for await state in activity.activityStateUpdates where Self.isOver(state) {
                    await self?.finished(activityId: activityId, systemId: systemId)
                    return
                }
            }
            return [tokens, states]
        }
        replaceObservation(activityId: activityId, systemId: systemId, start: start)
    }

    /// Stops following the activity registered under `activityId` and removes it from Pushee. Not needed when
    /// the activity ends on its own (`enter` notices that); use it when you end the activity yourself and want
    /// the token gone right away.
    public func exit(activityId: String) async throws {
        removeObservation(activityId: activityId, systemId: nil)
        try await engine.exitLiveActivity(activityId: activityId)
    }

    // MARK: Push to start

    /// Lets Pushee start activities of type `A` with a push (iOS 17.2+): registers the type's push-to-start
    /// token (and every new one), and registers each activity Pushee starts under the activity id it put in
    /// the attributes (`pushee.activity_id`). Call it once at launch, for example after creating `Pushee`.
    @available(iOS 17.2, *)
    public func setupPushToStart<A: ActivityAttributes & PusheeActivityAttributes>(for _: A.Type) {
        let activityType = String(describing: A.self)
        let engine = self.engine
        let logger = self.logger
        let tokens = Task {
            if let token = Activity<A>.pushToStartToken {
                await Self.setPushToStart(engine, logger, activityType: activityType, token: token)
            }
            for await token in Activity<A>.pushToStartTokenUpdates {
                await Self.setPushToStart(engine, logger, activityType: activityType, token: token)
            }
        }
        replaceTypeObservers(activityType: activityType, with: [tokens, makeActivityObserver(A.self)])
    }

    /// Registers activities of type `A` that carry a Pushee activity id in their attributes (`pushee`), both
    /// running ones and new ones. `setupPushToStart(for:)` already does this; use it alone on iOS 16.1 to
    /// 17.1, or when your app starts activities itself with `pushee` set.
    @available(iOS 16.1, *)
    public func observeActivities<A: ActivityAttributes & PusheeActivityAttributes>(for _: A.Type) {
        replaceTypeObservers(activityType: String(describing: A.self), with: [makeActivityObserver(A.self)])
    }

    /// `setupPushToStart(for: PusheeLiveActivityAttributes.self)` on iOS 17.2+, otherwise
    /// `observeActivities(for: PusheeLiveActivityAttributes.self)`. For apps that use the built-in attributes type.
    @available(iOS 16.1, *)
    public func setupDefault() {
        if #available(iOS 17.2, *) {
            setupPushToStart(for: PusheeLiveActivityAttributes.self)
        } else {
            observeActivities(for: PusheeLiveActivityAttributes.self)
        }
    }

    // MARK: Internals

    @available(iOS 16.1, *)
    private func makeActivityObserver<A: ActivityAttributes & PusheeActivityAttributes>(_: A.Type) -> Task<Void, Never> {
        Task { [weak self] in
            for activity in Activity<A>.activities {
                self?.enterIfPushee(activity)
            }
            for await activity in Activity<A>.activityUpdates {
                self?.enterIfPushee(activity)
            }
        }
    }

    @available(iOS 16.1, *)
    private func enterIfPushee<A: ActivityAttributes & PusheeActivityAttributes>(_ activity: Activity<A>) {
        guard let activityId = activity.attributes.pushee?.activityId else { return }
        guard !Self.isOver(activity.activityState) else { return }
        enter(activityId: activityId, activity: activity)
    }

    @available(iOS 16.1, *)
    private static func isOver(_ state: ActivityState) -> Bool {
        state == .ended || state == .dismissed
    }

    private func finished(activityId: String, systemId: String) async {
        // Only if this observation is still the current one (not replaced by a newer activity with the same id).
        guard removeObservation(activityId: activityId, systemId: systemId) else { return }
        do {
            try await engine.exitLiveActivity(activityId: activityId)
        } catch PusheeError.queued {
            logger.debug("Live Activity exit queued; it is sent once the device is registered or online.")
        } catch {
            logger.error("Removing a Live Activity token failed: \(error)")
        }
    }

    private func replaceObservation(activityId: String, systemId: String, start: () -> [Task<Void, Never>]) {
        lock.lock(); defer { lock.unlock() }
        if observations[activityId]?.systemId == systemId { return }
        observations[activityId]?.tasks.forEach { $0.cancel() }
        observations[activityId] = Observation(systemId: systemId, tasks: start())
    }

    /// Removes and cancels the observation; with `systemId`, only if it still belongs to that activity.
    @discardableResult
    private func removeObservation(activityId: String, systemId: String?) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let observation = observations[activityId] else { return systemId == nil }
        if let systemId, observation.systemId != systemId { return false }
        observations[activityId] = nil
        observation.tasks.forEach { $0.cancel() }
        return true
    }

    private func replaceTypeObservers(activityType: String, with tasks: [Task<Void, Never>]) {
        lock.lock(); defer { lock.unlock() }
        typeObservers[activityType]?.forEach { $0.cancel() }
        typeObservers[activityType] = tasks
    }

    private static func enter(_ engine: PusheeEngine, _ logger: PusheeLogger, activityId: String, activityType: String, token: Data) async {
        do {
            try await engine.enterLiveActivity(activityId: activityId, activityType: activityType, token: PushToken.hex(token))
        } catch PusheeError.queued {
            logger.debug("Live Activity token queued; it is sent once the device is registered or online.")
        } catch {
            logger.error("Registering a Live Activity token failed: \(error)")
        }
    }

    private static func setPushToStart(_ engine: PusheeEngine, _ logger: PusheeLogger, activityType: String, token: Data) async {
        do {
            try await engine.setPushToStartToken(PushToken.hex(token), activityType: activityType)
        } catch PusheeError.queued {
            logger.debug("Push-to-start token queued; it is sent once the device is registered or online.")
        } catch {
            logger.error("Registering a push-to-start token failed: \(error)")
        }
    }
}
#endif
