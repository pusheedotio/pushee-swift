import Foundation
import PusheeCore

/// Shows messages. The real one is a SwiftUI overlay window (iOS); tests use a fake.
protocol InAppPresenter: Sendable {
    /// Shows the message. False when it cannot be shown now (no active window scene): it is then not
    /// counted. Taps and dismissals come back through `interaction`.
    func present(_ message: InAppMessage, interaction: InAppInteraction) async -> Bool
    /// Removes the message on screen.
    func dismiss() async
}

/// What the presented message reports back. Safe to call from any thread, more than once.
struct InAppInteraction: Sendable {
    let buttonTapped: @Sendable (InAppButton) -> Void
    /// The close button, a tap outside a modal, a swipe on a banner, `dismiss_after_seconds`.
    let dismissed: @Sendable () -> Void
}

/// Used where there is no UI (the macOS test host): nothing is ever shown or counted.
struct NoInAppPresenter: InAppPresenter {
    func present(_ message: InAppMessage, interaction: InAppInteraction) async -> Bool { false }
    func dismiss() async {}
}

/// The app-facing side effects of button actions.
struct InAppEnvironment: Sendable {
    var openURL: @Sendable (URL) async -> Void
    var requestPushPermission: @Sendable () async -> Void
    /// Calls the click listeners (before the action is performed).
    var clicked: @Sendable (PusheeInAppClick) async -> Void
}

/// The app's trigger state and the pause switch, read by every evaluation. Lock-protected so the public
/// API can change it synchronously, in call order.
final class InAppLocalState: @unchecked Sendable {
    private let lock = NSLock()
    private var _triggers: [String: TagValue] = [:]
    private var _paused = false

    var triggers: [String: TagValue] { lock.lock(); defer { lock.unlock() }; return _triggers }
    var isPaused: Bool {
        get { lock.lock(); defer { lock.unlock() }; return _paused }
        set { lock.lock(); _paused = newValue; lock.unlock() }
    }

    func update(_ body: (inout [String: TagValue]) -> Void) {
        lock.lock(); body(&_triggers); lock.unlock()
    }
}

/// Sessions, fetching, evaluation and showing of in-app messages (docs/in-app-messages.md, "What the SDK
/// does"). One message at a time. Independent of UIKit so it runs in `swift test`.
actor InAppEngine {
    /// At most one fetch a minute.
    static let minimumFetchInterval: TimeInterval = 60
    /// A new session starts after at least this long in the background.
    static let sessionTimeout: TimeInterval = 30 * 60

    private let engine: PusheeEngine
    private let storage: InAppStorage
    private let local: InAppLocalState
    private let presenter: InAppPresenter
    private let environment: InAppEnvironment
    private let clock: PusheeClock
    private let sleeper: PusheeSleeper
    private let logger: PusheeLogger

    private(set) var messages: [InAppMessage]
    private(set) var sessionStartedAt: Date?
    private(set) var session: Int
    /// The id of the message on screen.
    private(set) var displayedMessageId: String?
    private var backgroundedAt: Date?
    private var lastFetchAt: Date?
    /// The session start found no subscriber: fetch (and evaluate the session start) once registered.
    private var fetchWaitsForRegistration = false
    private var timers: [Task<Void, Never>] = []
    /// Events are sent one after another, in the order they happened.
    private var eventChain: Task<Void, Never>?

    init(
        engine: PusheeEngine,
        keyValueStore: KeyValueStore,
        local: InAppLocalState,
        presenter: InAppPresenter,
        environment: InAppEnvironment,
        clock: PusheeClock,
        sleeper: PusheeSleeper,
        logger: PusheeLogger
    ) {
        self.engine = engine
        self.storage = InAppStorage(store: keyValueStore)
        self.local = local
        self.presenter = presenter
        self.environment = environment
        self.clock = clock
        self.sleeper = sleeper
        self.logger = logger
        self.session = storage.session
        self.messages = storage.cache.flatMap { InAppMessageDecoder.decodeList($0.body) } ?? []
    }

    // MARK: App lifecycle

    /// The first time in the process starts a session.
    func appDidBecomeActive() async {
        guard sessionStartedAt == nil else { return }
        await startSession()
    }

    func appDidEnterBackground() {
        backgroundedAt = clock.now
        cancelTimers()
    }

    /// After at least 30 minutes in the background a new session starts; otherwise the session goes on.
    func appWillEnterForeground() async {
        guard let since = backgroundedAt else { return }
        backgroundedAt = nil
        guard sessionStartedAt != nil else { return }
        if clock.now.timeIntervalSince(since) >= Self.sessionTimeout {
            await startSession()
        } else {
            scheduleSessionTimers()
        }
    }

    func startSession() async {
        session = storage.session + 1
        storage.session = session
        sessionStartedAt = clock.now
        cancelTimers()
        await refreshMessages()
        await evaluate(.sessionStart)
        scheduleSessionTimers()
    }

    /// Registration succeeded. When this session's fetch had no subscriber, fetch now and evaluate the
    /// session start (the first launch: the APNs token arrives after the app became active).
    func deviceRegistered() async {
        guard fetchWaitsForRegistration, sessionStartedAt != nil, backgroundedAt == nil else { return }
        fetchWaitsForRegistration = false
        lastFetchAt = nil
        await refreshMessages()
        await evaluate(.sessionStart)
        scheduleSessionTimers()
    }

    // MARK: Fetching

    /// `200` replaces the cache, `304` keeps it; errors keep it too (messages show offline).
    func refreshMessages() async {
        let subscriber = await engine.subscriberId
        if let cache = storage.cache, let cached = cache.subscriberId, let subscriber, cached != subscriber {
            storage.cache = nil
            messages = []
        }
        guard subscriber != nil else {
            fetchWaitsForRegistration = true
            return
        }
        let now = clock.now
        if let last = lastFetchAt, now.timeIntervalSince(last) < Self.minimumFetchInterval { return }
        lastFetchAt = now
        let cache = storage.cache
        do {
            let (fetch, fetchedFor) = try await engine.fetchInAppMessages(etag: cache?.etag)
            fetchWaitsForRegistration = false
            switch fetch {
            case let .modified(body, etag):
                guard let list = InAppMessageDecoder.decodeList(body) else {
                    logger.warning("In-app messages: unreadable list; keeping the cached one.")
                    return
                }
                storage.cache = InAppCache(subscriberId: fetchedFor, etag: etag, body: body)
                messages = list
                logger.debug("In-app messages: \(list.count) displayable.")
            case .notModified:
                logger.debug("In-app messages: not modified.")
            }
        } catch PusheeError.notRegistered {
            fetchWaitsForRegistration = true
        } catch {
            logger.info("In-app messages could not be fetched (\(error)); using the cached list.")
        }
    }

    // MARK: Evaluation

    func triggersChanged() async {
        await evaluate(.none)
    }

    func triggerEvent(_ name: String) async {
        await evaluate(.event(name))
    }

    /// Picks the eligible message with the highest priority and shows it. Nothing happens while a message
    /// is on screen or while paused (the evaluation is skipped, not queued).
    func evaluate(_ moment: InAppMoment) async {
        guard displayedMessageId == nil, !local.isPaused else { return }
        let context = InAppEvaluationContext(
            now: clock.now,
            moment: moment,
            sessionStartedAt: sessionStartedAt,
            session: session,
            triggers: local.triggers,
            states: storage.states
        )
        guard let message = InAppEvaluator.select(from: messages, context: context) else { return }
        let id = message.id
        displayedMessageId = id
        let interaction = InAppInteraction(
            buttonTapped: { [weak self] button in Task { await self?.buttonTapped(button, messageId: id) } },
            dismissed: { [weak self] in Task { await self?.dismissed(messageId: id) } }
        )
        guard await presenter.present(message, interaction: interaction) else {
            if displayedMessageId == id { displayedMessageId = nil }
            logger.debug("In-app message \(id) could not be shown now.")
            return
        }
        storage.recordImpression(of: id, at: clock.now, session: session)
        send(.impression, messageId: id, buttonId: nil)
    }

    // MARK: Interaction

    /// Reports `click`, calls the click listener, closes the message and performs the action
    /// (no extra `dismiss`).
    func buttonTapped(_ button: InAppButton, messageId: String) async {
        guard displayedMessageId == messageId else { return }
        displayedMessageId = nil
        send(.click, messageId: messageId, buttonId: button.id)
        await environment.clicked(PusheeInAppClick(messageId: messageId, buttonId: button.id, action: button.action))
        await presenter.dismiss()
        switch button.action {
        case .dismiss:
            break
        case let .openURL(url), let .deepLink(url):
            await environment.openURL(url)
        case .requestPushPermission:
            await environment.requestPushPermission()
        case let .setTag(key, value):
            do {
                _ = try await engine.updateTags([key: .set(value)])
            } catch {
                logger.debug("In-app set_tag: \(error)")
            }
        case let .trackEvent(name):
            await evaluate(.event(name))
        }
    }

    func dismissed(messageId: String) async {
        guard displayedMessageId == messageId else { return }
        displayedMessageId = nil
        await presenter.dismiss()
        send(.dismiss, messageId: messageId, buttonId: nil)
    }

    // MARK: Events

    private func send(_ type: PusheeInAppEventType, messageId: String, buttonId: String?) {
        let previous = eventChain
        let engine = self.engine
        eventChain = Task {
            await previous?.value
            await engine.sendInAppMessageEvent(messageId: messageId, type: type, buttonId: buttonId)
        }
    }

    /// Waits until every event reported so far was sent or dropped.
    func eventsSent() async {
        await eventChain?.value
    }

    // MARK: Session timers

    /// One timer per `session_time` threshold not reached yet in this session.
    private func scheduleSessionTimers() {
        cancelTimers()
        guard let started = sessionStartedAt, backgroundedAt == nil else { return }
        let elapsed = clock.now.timeIntervalSince(started)
        var thresholds = Set<Int>()
        for message in messages {
            for case let .sessionTime(seconds) in message.triggers { thresholds.insert(seconds) }
        }
        let currentSession = session
        let sleeper = self.sleeper
        for seconds in thresholds.sorted() where TimeInterval(seconds) > elapsed {
            let delay = TimeInterval(seconds) - elapsed
            timers.append(Task { [weak self] in
                do { try await sleeper.sleep(seconds: delay) } catch { return }
                await self?.sessionTimeReached(session: currentSession)
            })
        }
    }

    private func sessionTimeReached(session expected: Int) async {
        guard expected == session, backgroundedAt == nil, !Task.isCancelled else { return }
        await evaluate(.none)
    }

    private func cancelTimers() {
        for timer in timers { timer.cancel() }
        timers = []
    }

    /// The pending timers (tests).
    var timerTasks: [Task<Void, Never>] { timers }
}
