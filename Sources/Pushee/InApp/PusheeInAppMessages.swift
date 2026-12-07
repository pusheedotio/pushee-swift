import Foundation
import PusheeCore

/// In-app messages: modals, banners, full-screen takeovers and cards shown inside the running app.
/// Reach it as `pushee.inAppMessages`.
///
/// ```swift
/// pushee.inAppMessages.addTrigger("level", 7)
/// pushee.inAppMessages.triggerEvent("checkout_done")
/// pushee.inAppMessages.onClick { click in print(click.messageId, click.buttonId) }
/// ```
///
/// Messages are fetched when a session starts (the app comes to the foreground for the first time, or
/// again after 30 minutes in the background) and shown when their triggers hold. See docs/in-app-messages.md.
public final class PusheeInAppMessages: @unchecked Sendable {
    let engine: InAppEngine
    let local: InAppLocalState
    let clicks: InAppClickListeners
    private let logger: PusheeLogger

    init(engine: InAppEngine, local: InAppLocalState, clicks: InAppClickListeners, logger: PusheeLogger) {
        self.engine = engine
        self.local = local
        self.clicks = clicks
        self.logger = logger
    }

    // MARK: Triggers

    /// Sets a trigger (memory only, cleared when the app process ends) and evaluates the messages.
    /// Keys are 1 to 64 characters of `A-Z a-z 0-9 _ . : -`; string values at most 256 characters.
    public func addTrigger(_ key: String, _ value: TagValue) {
        addTriggers([key: value])
    }

    /// Sets several triggers at once (one evaluation).
    public func addTriggers(_ triggers: [String: TagValue]) {
        let valid = triggers.filter { key, value in
            guard Self.isValidName(key) else {
                logger.warning("In-app trigger key \"\(key)\" ignored: use 1 to 64 characters of A-Z a-z 0-9 _ . : -")
                return false
            }
            if case let .string(string) = value, string.count > 256 {
                logger.warning("In-app trigger \"\(key)\" ignored: string values are at most 256 characters.")
                return false
            }
            return true
        }
        guard !valid.isEmpty else { return }
        local.update { current in current.merge(valid) { _, new in new } }
        evaluate()
    }

    public func removeTrigger(_ key: String) {
        removeTriggers([key])
    }

    public func removeTriggers(_ keys: [String]) {
        local.update { current in for key in keys { current[key] = nil } }
        evaluate()
    }

    public func clearTriggers() {
        local.update { $0.removeAll() }
        evaluate()
    }

    /// The current trigger state.
    public var triggers: [String: TagValue] { local.triggers }

    /// Reports an app event for `event` triggers. Local only: nothing is sent to Pushee.
    /// Names are 1 to 64 characters of `A-Z a-z 0-9 _ . : -`, case sensitive.
    public func triggerEvent(_ name: String) {
        guard Self.isValidName(name) else {
            logger.warning("In-app event \"\(name)\" ignored: use 1 to 64 characters of A-Z a-z 0-9 _ . : -")
            return
        }
        let engine = self.engine
        Task { await engine.triggerEvent(name) }
    }

    // MARK: Pause

    /// While paused nothing is shown (evaluations are skipped, not queued). A message already on screen stays.
    public func pause() { local.isPaused = true }

    public func resume() { local.isPaused = false }

    public var isPaused: Bool { local.isPaused }

    // MARK: Click listener

    /// Called on the main queue when a button of an in-app message is tapped, before the SDK performs its
    /// action (open the URL, set the tag, ...).
    @discardableResult
    public func onClick(_ handler: @escaping @Sendable (PusheeInAppClick) -> Void) -> PusheeSubscription {
        clicks.add(handler)
    }

    // MARK: Helpers

    private func evaluate() {
        let engine = self.engine
        Task { await engine.triggersChanged() }
    }

    static func isValidName(_ name: String) -> Bool {
        name.range(of: #"^[A-Za-z0-9_.:-]{1,64}$"#, options: .regularExpression) != nil
    }
}

/// The click listeners, called on the callback queue (main).
final class InAppClickListeners: @unchecked Sendable {
    private let lock = NSLock()
    private var handlers: [UUID: @Sendable (PusheeInAppClick) -> Void] = [:]
    private let callbackQueue: DispatchQueue

    init(callbackQueue: DispatchQueue = .main) {
        self.callbackQueue = callbackQueue
    }

    func add(_ handler: @escaping @Sendable (PusheeInAppClick) -> Void) -> PusheeSubscription {
        let id = UUID()
        lock.lock(); handlers[id] = handler; lock.unlock()
        return PusheeSubscription { [weak self] in
            guard let self else { return }
            self.lock.lock(); self.handlers[id] = nil; self.lock.unlock()
        }
    }

    /// Runs the listeners and returns when they are done (so the action runs after them).
    func emit(_ click: PusheeInAppClick) async {
        let current = snapshot()
        guard !current.isEmpty else { return }
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            callbackQueue.async {
                for handler in current { handler(click) }
                continuation.resume()
            }
        }
    }

    private func snapshot() -> [@Sendable (PusheeInAppClick) -> Void] {
        lock.lock(); defer { lock.unlock() }
        return Array(handlers.values)
    }
}
