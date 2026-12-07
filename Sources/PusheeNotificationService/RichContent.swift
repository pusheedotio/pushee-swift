import Foundation
import CryptoKit
import PusheeCore
#if canImport(UserNotifications)
import UserNotifications
#endif

/// Builds the `UNNotificationCategory` for a push's action buttons.
///
/// The payload has no `aps.category`; the SDK defines the scheme: `pushee.` followed by the first 16 hex
/// characters of SHA-256 over the action ids and titles. The same buttons always give the same category,
/// so categories are reused instead of piling up.
public enum PusheeCategories {
    public static let identifierPrefix = "pushee."
    /// At most this many Pushee categories are kept registered (the newest ones).
    public static let maxRegistered = 32
    static let orderKey = "io.pushee.categories"

    public static func identifier(for actions: [PusheeAction]) -> String {
        var material = ""
        for action in actions {
            material += "\(action.id.utf8.count):\(action.id)\(action.title.utf8.count):\(action.title);"
        }
        let digest = SHA256.hash(data: Data(material.utf8))
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return identifierPrefix + hex.prefix(16)
    }

    #if canImport(UserNotifications)
    public static func category(for actions: [PusheeAction], openApp: Bool) -> UNNotificationCategory {
        let unActions = actions.prefix(3).map { action in
            UNNotificationAction(identifier: action.id, title: action.title, options: openApp ? [.foreground] : [])
        }
        return UNNotificationCategory(identifier: identifier(for: actions), actions: Array(unActions), intentIdentifiers: [], options: [])
    }

    /// The new category set: everything that is not Pushee's is kept as it is; Pushee's are capped at
    /// `limit`, dropping the least recently used (by `order`, oldest first).
    public static func merged(
        existing: Set<UNNotificationCategory>,
        adding category: UNNotificationCategory,
        order: [String],
        limit: Int = maxRegistered
    ) -> (categories: Set<UNNotificationCategory>, order: [String]) {
        var newOrder = order.filter { $0 != category.identifier }
        newOrder.append(category.identifier)
        var result = existing.filter { $0.identifier != category.identifier }
        result.insert(category)
        let pushee = result.filter { $0.identifier.hasPrefix(identifierPrefix) }
        if pushee.count > limit {
            let keep = Set(newOrder.suffix(limit))
            result = result.filter { !$0.identifier.hasPrefix(identifierPrefix) || keep.contains($0.identifier) }
            // Categories registered without order info (older installs) are dropped first.
            let remaining = result.filter { $0.identifier.hasPrefix(identifierPrefix) }
            if remaining.count > limit {
                let extra = remaining.filter { !keep.contains($0.identifier) }
                result.subtract(extra)
            }
        }
        let registered = Set(result.map(\.identifier))
        return (result, Array(newOrder.filter { registered.contains($0) }.suffix(limit)))
    }
    #endif
}

/// Downloads `pushee.image` into a temporary file that `UNNotificationAttachment` can take.
public struct PusheeImageDownloader: Sendable {
    private let transport: HTTPTransport
    private let timeout: TimeInterval
    private let maxBytes: Int
    private let directory: URL

    public init(transport: HTTPTransport, timeout: TimeInterval = 15, maxBytes: Int = 10 * 1024 * 1024, directory: URL = FileManager.default.temporaryDirectory) {
        self.transport = transport
        self.timeout = timeout
        self.maxBytes = maxBytes
        self.directory = directory
    }

    public enum DownloadError: Error, Equatable {
        case notHTTPS
        case status(Int)
        case tooLarge
        case notAnImage
    }

    /// Returns the file URL, with an extension iOS recognises (jpg, png, gif, heic, webp).
    public func download(_ url: URL) async throws -> URL {
        guard url.scheme?.lowercased() == "https" else { throw DownloadError.notHTTPS }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "GET"
        let response = try await transport.send(request)
        guard response.status == 200 else { throw DownloadError.status(response.status) }
        guard !response.body.isEmpty, response.body.count <= maxBytes else { throw DownloadError.tooLarge }
        guard let ext = Self.fileExtension(contentType: response.header("Content-Type"), url: url, data: response.body) else {
            throw DownloadError.notAnImage
        }
        let file = directory.appendingPathComponent("pushee-\(UUID().uuidString).\(ext)")
        try response.body.write(to: file, options: .atomic)
        return file
    }

    static func fileExtension(contentType: String?, url: URL, data: Data) -> String? {
        let type = contentType?.split(separator: ";").first.map { $0.trimmingCharacters(in: .whitespaces).lowercased() }
        switch type {
        case "image/jpeg", "image/jpg", "image/pjpeg": return "jpg"
        case "image/png": return "png"
        case "image/gif": return "gif"
        case "image/heic", "image/heif": return "heic"
        case "image/webp": return "webp"
        default: break
        }
        switch url.pathExtension.lowercased() {
        case "jpg", "jpeg": return "jpg"
        case "png": return "png"
        case "gif": return "gif"
        case "heic", "heif": return "heic"
        case "webp": return "webp"
        default: break
        }
        // Magic numbers, for CDNs that answer application/octet-stream without an extension.
        let bytes = [UInt8](data.prefix(12))
        if bytes.starts(with: [0xFF, 0xD8, 0xFF]) { return "jpg" }
        if bytes.starts(with: [0x89, 0x50, 0x4E, 0x47]) { return "png" }
        if bytes.starts(with: [0x47, 0x49, 0x46, 0x38]) { return "gif" }
        if bytes.count >= 12, bytes[0...3] == [0x52, 0x49, 0x46, 0x46], bytes[8...11] == [0x57, 0x45, 0x42, 0x50] { return "webp" }
        return nil
    }
}
