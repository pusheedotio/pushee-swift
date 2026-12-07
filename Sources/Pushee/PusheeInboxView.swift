#if canImport(SwiftUI)
import Foundation
import PusheeCore
import SwiftUI

/// The texts of `PusheeInboxView`. Defaults are English; pass your own for other languages.
public struct PusheeInboxStrings: Sendable {
    public var markAllRead: String
    public var emptyTitle: String
    public var emptyMessage: String
    public var errorTitle: String
    public var errorMessage: String
    public var retry: String
    public var delete: String
    public var markRead: String
    public var markUnread: String
    public var unread: String

    public init(
        markAllRead: String = "Mark all read",
        emptyTitle: String = "No messages",
        emptyMessage: String = "Messages you receive will show up here.",
        errorTitle: String = "Could not load messages",
        errorMessage: String = "Check your connection and try again.",
        retry: String = "Try again",
        delete: String = "Delete",
        markRead: String = "Mark as read",
        markUnread: String = "Mark as unread",
        unread: String = "Unread"
    ) {
        self.markAllRead = markAllRead
        self.emptyTitle = emptyTitle
        self.emptyMessage = emptyMessage
        self.errorTitle = errorTitle
        self.errorMessage = errorMessage
        self.retry = retry
        self.delete = delete
        self.markRead = markRead
        self.markUnread = markUnread
        self.unread = unread
    }
}

/// A drop-in Message Center list.
///
/// ```swift
/// NavigationView {
///     PusheeInboxView(inbox: pushee.inbox) { message in
///         if let link = message.deepLink, let url = URL(string: link) { openURL(url) }
///     }
///     .navigationTitle("Inbox")
/// }
/// ```
///
/// Unread dot, title, body, relative time and image per row; pull-to-refresh; the next page loads when the last
/// row appears; a tap marks the message read and calls `onSelect` (the app decides where to go, for example
/// `message.deepLink`); swipe left to delete, swipe right to toggle read; "Mark all read" in the toolbar (put the
/// view in a navigation container to show it). Opening a message here does not report a push `opened` event.
/// Pass `row` to draw rows yourself.
public struct PusheeInboxView<Row: View>: View {
    @ObservedObject private var inbox: PusheeInbox
    private let strings: PusheeInboxStrings
    private let showsMarkAllRead: Bool
    private let onSelect: @MainActor (PusheeInboxMessage) -> Void
    private let row: (PusheeInboxMessage) -> Row

    /// - Parameters:
    ///   - inbox: `pushee.inbox`.
    ///   - strings: the texts (localize them here).
    ///   - showsMarkAllRead: show the "Mark all read" toolbar button.
    ///   - onSelect: called on tap, after the message is marked read.
    ///   - row: draws one row.
    public init(
        inbox: PusheeInbox,
        strings: PusheeInboxStrings = PusheeInboxStrings(),
        showsMarkAllRead: Bool = true,
        onSelect: @escaping @MainActor (PusheeInboxMessage) -> Void = { _ in },
        @ViewBuilder row: @escaping (PusheeInboxMessage) -> Row
    ) {
        self.inbox = inbox
        self.strings = strings
        self.showsMarkAllRead = showsMarkAllRead
        self.onSelect = onSelect
        self.row = row
    }

    @ViewBuilder
    public var body: some View {
        if showsMarkAllRead {
            loadingContent.toolbar {
                ToolbarItem(placement: .primaryAction) {
                    Button(strings.markAllRead) {
                        Task { try? await inbox.markAllRead() }
                    }
                    .disabled(inbox.unreadCount == 0)
                }
            }
        } else {
            loadingContent
        }
    }

    private var loadingContent: some View {
        content.task {
            if !inbox.hasLoaded && !inbox.isLoading { await inbox.refresh() }
        }
    }

    @ViewBuilder
    private var content: some View {
        if inbox.messages.isEmpty && !inbox.hasLoaded && inbox.lastError == nil {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            List {
                if inbox.messages.isEmpty {
                    placeholder
                } else {
                    ForEach(inbox.messages) { message in
                        messageRow(message)
                    }
                    if inbox.isLoadingMore {
                        HStack { Spacer(); ProgressView(); Spacer() }
                    }
                }
            }
            .listStyle(.plain)
            .refreshable { await inbox.refresh() }
        }
    }

    private func messageRow(_ message: PusheeInboxMessage) -> some View {
        Button {
            select(message)
        } label: {
            row(message).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button(role: .destructive) {
                Task { try? await inbox.delete(message.id) }
            } label: {
                Label(strings.delete, systemImage: "trash")
            }
        }
        .swipeActions(edge: .leading) {
            Button {
                toggleRead(message)
            } label: {
                Label(message.isRead ? strings.markUnread : strings.markRead,
                      systemImage: message.isRead ? "envelope.badge" : "envelope.open")
            }
            .tint(.accentColor)
        }
        .accessibilityAction(named: Text(message.isRead ? strings.markUnread : strings.markRead)) { toggleRead(message) }
        .accessibilityAction(named: Text(strings.delete)) {
            Task { try? await inbox.delete(message.id) }
        }
        .onAppear {
            if message.id == inbox.messages.last?.id {
                Task { await inbox.loadMore() }
            }
        }
    }

    @ViewBuilder
    private var placeholder: some View {
        if inbox.lastError != nil {
            VStack(spacing: 8) {
                Image(systemName: "exclamationmark.triangle")
                    .font(.largeTitle)
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
                Text(strings.errorTitle).font(.headline)
                Text(strings.errorMessage).font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center)
                Button(strings.retry) { Task { await inbox.refresh() } }
                    .padding(.top, 4)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 48)
        } else {
            VStack(spacing: 8) {
                Image(systemName: "tray")
                    .font(.largeTitle)
                    .foregroundColor(.secondary)
                    .accessibilityHidden(true)
                Text(strings.emptyTitle).font(.headline)
                Text(strings.emptyMessage).font(.subheadline).foregroundColor(.secondary).multilineTextAlignment(.center)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 48)
            .accessibilityElement(children: .combine)
        }
    }

    private func select(_ message: PusheeInboxMessage) {
        if !message.isRead {
            Task { try? await inbox.markRead(message.id) }
        }
        onSelect(message)
    }

    private func toggleRead(_ message: PusheeInboxMessage) {
        Task {
            if message.isRead {
                try? await inbox.markUnread(message.id)
            } else {
                try? await inbox.markRead(message.id)
            }
        }
    }
}

extension PusheeInboxView where Row == PusheeInboxRow {
    /// The inbox with the default row.
    public init(
        inbox: PusheeInbox,
        strings: PusheeInboxStrings = PusheeInboxStrings(),
        showsMarkAllRead: Bool = true,
        onSelect: @escaping @MainActor (PusheeInboxMessage) -> Void = { _ in }
    ) {
        self.init(inbox: inbox, strings: strings, showsMarkAllRead: showsMarkAllRead, onSelect: onSelect) { message in
            PusheeInboxRow(message: message, unreadLabel: strings.unread)
        }
    }
}

/// The default row of `PusheeInboxView`: unread dot, title, body, relative time and the image. Uses system colors,
/// so it follows light and dark mode.
public struct PusheeInboxRow: View {
    public let message: PusheeInboxMessage
    public let unreadLabel: String

    public init(message: PusheeInboxMessage, unreadLabel: String = "Unread") {
        self.message = message
        self.unreadLabel = unreadLabel
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Circle()
                .fill(message.isRead ? Color.clear : Color.accentColor)
                .frame(width: 8, height: 8)
                .padding(.top, 6)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 4) {
                HStack(alignment: .firstTextBaseline) {
                    Text(message.title)
                        .font(.body.weight(message.isRead ? .regular : .semibold))
                        .foregroundColor(.primary)
                        .lineLimit(2)
                    Spacer(minLength: 8)
                    Text(relativeTime)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                if let body = message.body, !body.isEmpty {
                    Text(body)
                        .font(.subheadline)
                        .foregroundColor(.secondary)
                        .lineLimit(3)
                }
            }
            if let url = message.imageURL {
                AsyncImage(url: url) { image in
                    image.resizable().scaledToFill()
                } placeholder: {
                    Color.secondary.opacity(0.15)
                }
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 8))
                .accessibilityHidden(true)
            }
        }
        .padding(.vertical, 6)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityAddTraits(.isButton)
    }

    private var relativeTime: String {
        PusheeInboxRow.relativeFormatter.localizedString(for: message.createdAt, relativeTo: Date())
    }

    private var accessibilityText: String {
        var parts: [String] = []
        if !message.isRead { parts.append(unreadLabel) }
        parts.append(message.title)
        if let body = message.body, !body.isEmpty { parts.append(body) }
        parts.append(relativeTime)
        return parts.joined(separator: ", ")
    }

    private static let relativeFormatter: RelativeDateTimeFormatter = {
        let formatter = RelativeDateTimeFormatter()
        formatter.unitsStyle = .short
        return formatter
    }()
}
#endif
