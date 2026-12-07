import Foundation
import PusheeCore
#if canImport(Combine)
import Combine
#endif

/// The Message Center (inbox) of this device's owner: the signed-in, identity-verified user (shared by all their
/// devices), otherwise this device. Get it with `pushee.inbox`.
///
/// Two layers in one object:
/// - API calls that map one-to-one to the contract (`list`, `fetchUnreadCount`, `markRead`, `markUnread`,
///   `markAllRead`, `delete`). They throw `PusheeError`; they are retried like the other device calls (network,
///   5xx, 429 with backoff; a 401 re-registers once) but never queued.
/// - Observable state for UI (`messages`, `unreadCount`, `isLoading`, ...), kept up to date by those calls and by
///   `refresh()` / `loadMore()`. `PusheeInboxView` is built on it; use it for your own UI or a badge.
///
/// The unread count is refreshed when the app comes to the foreground and when a push arrives in the foreground,
/// once the inbox has been used (`pushee.inbox` was read).
@MainActor
public final class PusheeInbox: ObservableObject {
    /// The loaded messages, newest first (pages from `refresh()` and `loadMore()`).
    @Published public private(set) var messages: [PusheeInboxMessage] = []
    /// Unread messages in the whole inbox.
    @Published public private(set) var unreadCount: Int = 0
    /// True while `refresh()` loads the first page.
    @Published public private(set) var isLoading = false
    /// True while `loadMore()` loads the next page.
    @Published public private(set) var isLoadingMore = false
    /// True once the first page was loaded successfully.
    @Published public private(set) var hasLoaded = false
    /// Whether `loadMore()` can load another page.
    @Published public private(set) var hasMore = false
    /// The error of the last failed `refresh()` / `loadMore()`, cleared by the next success.
    @Published public private(set) var lastError: PusheeError?

    /// Messages per page for `refresh()` / `loadMore()` (1 to 50).
    public var pageSize: Int = PusheeInboxLimits.defaultPageSize {
        didSet { pageSize = min(max(pageSize, 1), PusheeInboxLimits.maxPageSize) }
    }

    private let engine: PusheeEngine
    private var nextCursor: String?
    /// Bumped by `refresh()` and `reset()` so an older page that arrives late is dropped.
    private var generation = 0

    nonisolated init(engine: PusheeEngine) {
        self.engine = engine
    }

    // MARK: API

    /// One page of the inbox, newest first. `cursor` is `nextCursor` of the previous page. Also updates
    /// `unreadCount`; does not change `messages`.
    public func list(limit: Int? = nil, cursor: String? = nil, unreadOnly: Bool = false) async throws -> PusheeInboxPage {
        let page = try await engine.inboxRequest { api, subscriber, secret in
            try await api.inboxList(subscriberId: subscriber, deviceSecret: secret, limit: limit, cursor: cursor, unreadOnly: unreadOnly)
        }
        unreadCount = page.unreadCount
        return page
    }

    /// Fetches the unread count and updates `unreadCount`.
    @discardableResult
    public func fetchUnreadCount() async throws -> Int {
        let count = try await engine.inboxRequest { api, subscriber, secret in
            try await api.inboxUnreadCount(subscriberId: subscriber, deviceSecret: secret)
        }
        unreadCount = count
        return count
    }

    /// Marks a message read (idempotent). The local state changes at once and is restored if the call fails.
    @discardableResult
    public func markRead(_ messageId: String) async throws -> PusheeInboxMessage {
        try await setRead(messageId, read: true)
    }

    /// Marks a message unread again (idempotent).
    @discardableResult
    public func markUnread(_ messageId: String) async throws -> PusheeInboxMessage {
        try await setRead(messageId, read: false)
    }

    /// Marks every message read.
    public func markAllRead() async throws {
        let previous = (messages, unreadCount)
        let now = Date()
        messages = messages.map { $0.isRead ? $0 : $0.withRead(true, at: now) }
        unreadCount = 0
        do {
            let count = try await engine.inboxRequest { api, subscriber, secret in
                try await api.inboxMarkAllRead(subscriberId: subscriber, deviceSecret: secret)
            }
            unreadCount = count
        } catch {
            (messages, unreadCount) = previous
            throw error
        }
    }

    /// Deletes a message. Deleting an unknown or already deleted message is not an error.
    public func delete(_ messageId: String) async throws {
        let index = messages.firstIndex { $0.id == messageId }
        let removed = index.map { messages.remove(at: $0) }
        if let removed, !removed.isRead { unreadCount = max(0, unreadCount - 1) }
        do {
            try await engine.inboxRequest { api, subscriber, secret in
                try await api.inboxDelete(subscriberId: subscriber, deviceSecret: secret, messageId: messageId)
            }
        } catch {
            if let removed, let index {
                messages.insert(removed, at: min(index, messages.count))
                if !removed.isRead { unreadCount += 1 }
            }
            throw error
        }
    }

    // MARK: State

    /// Loads the first page again (pull-to-refresh). Errors go to `lastError`, never thrown.
    public func refresh() async {
        generation += 1
        let current = generation
        isLoading = true
        defer { if current == generation { isLoading = false } }
        do {
            let page = try await list(limit: pageSize)
            guard current == generation else { return }
            messages = page.messages
            nextCursor = page.nextCursor
            hasMore = page.nextCursor != nil
            hasLoaded = true
            lastError = nil
        } catch {
            guard current == generation else { return }
            lastError = error as? PusheeError ?? .invalidResponse
        }
    }

    /// Loads the next page (infinite scroll). Does nothing while a page is loading or when there is none.
    public func loadMore() async {
        guard hasMore, !isLoadingMore, !isLoading, let cursor = nextCursor else { return }
        let current = generation
        isLoadingMore = true
        defer { isLoadingMore = false }
        do {
            let page = try await list(limit: pageSize, cursor: cursor)
            guard current == generation else { return }
            let known = Set(messages.map(\.id))
            messages.append(contentsOf: page.messages.filter { !known.contains($0.id) })
            nextCursor = page.nextCursor
            hasMore = page.nextCursor != nil
            lastError = nil
        } catch {
            guard current == generation else { return }
            lastError = error as? PusheeError ?? .invalidResponse
        }
    }

    /// The device's owner changed (login / logout): drop what is shown and load again.
    func ownerChanged() async {
        generation += 1
        messages = []
        nextCursor = nil
        hasMore = false
        lastError = nil
        if hasLoaded {
            hasLoaded = false
            await refresh()
        } else {
            await refreshUnreadCountQuietly()
        }
    }

    /// For the foreground / push-received triggers: failures (not registered yet, offline) are ignored.
    func refreshUnreadCountQuietly() async {
        _ = try? await fetchUnreadCount()
    }

    // MARK: Helpers

    private func setRead(_ messageId: String, read: Bool) async throws -> PusheeInboxMessage {
        let index = messages.firstIndex { $0.id == messageId }
        let previous = index.map { messages[$0] }
        if let index, let previous, previous.isRead != read {
            messages[index] = previous.withRead(read)
            unreadCount = max(0, unreadCount + (read ? -1 : 1))
        }
        do {
            let updated = try await engine.inboxRequest { api, subscriber, secret in
                try await api.inboxSetRead(subscriberId: subscriber, deviceSecret: secret, messageId: messageId, read: read)
            }
            if let current = messages.firstIndex(where: { $0.id == messageId }) { messages[current] = updated }
            return updated
        } catch {
            if let previous, let current = messages.firstIndex(where: { $0.id == messageId }), messages[current].isRead != previous.isRead {
                messages[current] = previous
                unreadCount = max(0, unreadCount + (read ? 1 : -1))
            }
            throw error
        }
    }
}
