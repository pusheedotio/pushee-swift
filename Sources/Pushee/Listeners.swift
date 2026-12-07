import Foundation
import PusheeCore

/// Returned by the `on...` methods. Call `cancel()` to stop receiving callbacks; dropping the token does
/// NOT cancel (so `pushee.onNotificationOpened { ... }` without storing the token keeps working).
public final class PusheeSubscription: @unchecked Sendable {
    private let lock = NSLock()
    private var onCancel: (() -> Void)?

    init(onCancel: @escaping () -> Void) {
        self.onCancel = onCancel
    }

    public func cancel() {
        lock.lock()
        let action = onCancel
        onCancel = nil
        lock.unlock()
        action?()
    }
}

/// Fan-out of SDK callbacks to closures (called on the main queue) and async streams.
final class ListenerRegistry: @unchecked Sendable {
    typealias ReceivedHandler = @Sendable (PusheeNotification) -> Void
    typealias OpenedHandler = @Sendable (PusheeNotificationOpen) -> Void
    typealias ErrorHandler = @Sendable (PusheeError) -> Void
    typealias IdentityHandler = @Sendable (String) -> Void

    private let lock = NSLock()
    private var received: [UUID: ReceivedHandler] = [:]
    private var opened: [UUID: OpenedHandler] = [:]
    private var errors: [UUID: ErrorHandler] = [:]
    private var identity: [UUID: IdentityHandler] = [:]
    private var receivedStreams: [UUID: AsyncStream<PusheeNotification>.Continuation] = [:]
    private var openedStreams: [UUID: AsyncStream<PusheeNotificationOpen>.Continuation] = [:]
    /// A tap that arrived before anyone listened (cold start). Replayed to the first opened listener.
    private var pendingOpens: [PusheeNotificationOpen] = []
    private let callbackQueue: DispatchQueue

    init(callbackQueue: DispatchQueue = .main) {
        self.callbackQueue = callbackQueue
    }

    func addReceived(_ handler: @escaping ReceivedHandler) -> PusheeSubscription {
        let id = UUID()
        lock.lock(); received[id] = handler; lock.unlock()
        return PusheeSubscription { [weak self] in self?.locked { self?.received[id] = nil } }
    }

    func addOpened(_ handler: @escaping OpenedHandler) -> PusheeSubscription {
        let id = UUID()
        lock.lock()
        opened[id] = handler
        let replay = pendingOpens
        pendingOpens = []
        lock.unlock()
        for open in replay { callbackQueue.async { handler(open) } }
        return PusheeSubscription { [weak self] in self?.locked { self?.opened[id] = nil } }
    }

    func addError(_ handler: @escaping ErrorHandler) -> PusheeSubscription {
        let id = UUID()
        lock.lock(); errors[id] = handler; lock.unlock()
        return PusheeSubscription { [weak self] in self?.locked { self?.errors[id] = nil } }
    }

    func addIdentityNeeded(_ handler: @escaping IdentityHandler) -> PusheeSubscription {
        let id = UUID()
        lock.lock(); identity[id] = handler; lock.unlock()
        return PusheeSubscription { [weak self] in self?.locked { self?.identity[id] = nil } }
    }

    func receivedStream() -> AsyncStream<PusheeNotification> {
        AsyncStream { continuation in
            let id = UUID()
            locked { receivedStreams[id] = continuation }
            continuation.onTermination = { [weak self] _ in self?.locked { self?.receivedStreams[id] = nil } }
        }
    }

    func openedStream() -> AsyncStream<PusheeNotificationOpen> {
        AsyncStream { continuation in
            let id = UUID()
            let replay: [PusheeNotificationOpen] = locked {
                openedStreams[id] = continuation
                let pending = pendingOpens
                pendingOpens = []
                return pending
            }
            for open in replay { continuation.yield(open) }
            continuation.onTermination = { [weak self] _ in self?.locked { self?.openedStreams[id] = nil } }
        }
    }

    func emitReceived(_ notification: PusheeNotification) {
        let (handlers, streams) = locked { (Array(received.values), Array(receivedStreams.values)) }
        for stream in streams { stream.yield(notification) }
        for handler in handlers { callbackQueue.async { handler(notification) } }
    }

    func emitOpened(_ open: PusheeNotificationOpen) {
        let (handlers, streams): ([OpenedHandler], [AsyncStream<PusheeNotificationOpen>.Continuation]) = locked {
            if opened.isEmpty && openedStreams.isEmpty {
                pendingOpens = Array((pendingOpens + [open]).suffix(5))
                return ([], [])
            }
            return (Array(opened.values), Array(openedStreams.values))
        }
        for stream in streams { stream.yield(open) }
        for handler in handlers { callbackQueue.async { handler(open) } }
    }

    func emitError(_ error: PusheeError) {
        let handlers = locked { Array(errors.values) }
        for handler in handlers { callbackQueue.async { handler(error) } }
    }

    func emitIdentityNeeded(_ externalId: String) {
        let handlers = locked { Array(identity.values) }
        for handler in handlers { callbackQueue.async { handler(externalId) } }
    }

    private func locked<T>(_ body: () -> T) -> T {
        lock.lock(); defer { lock.unlock() }
        return body()
    }
}
