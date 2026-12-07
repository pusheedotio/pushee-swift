import Foundation

extension PusheeValidation {
    public static let liveActivityIdMaxLength = 128
    public static let liveActivityTypeMaxLength = 128
    public static let liveActivityTokenLength = 16...400

    /// `^[A-Za-z0-9._:-]{1,128}$`
    public static func validateLiveActivityId(_ id: String) throws {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._:-")
        guard (1...liveActivityIdMaxLength).contains(id.unicodeScalars.count),
              id.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw PusheeError.invalidArgument("activity id must be 1 to \(liveActivityIdMaxLength) characters from A-Z, a-z, 0-9, . _ : -")
        }
    }

    /// `^[A-Za-z_][A-Za-z0-9_.]{0,127}$` (the Swift name of the `ActivityAttributes` type).
    public static func validateLiveActivityType(_ type: String) throws {
        let first = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz_")
        let rest = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789_.")
        let scalars = Array(type.unicodeScalars)
        guard let head = scalars.first, scalars.count <= liveActivityTypeMaxLength,
              first.contains(head), scalars.dropFirst().allSatisfy({ rest.contains($0) }) else {
            throw PusheeError.invalidArgument("activity type must match [A-Za-z_][A-Za-z0-9_.]{0,127}")
        }
    }

    /// Lowercases and checks a Live Activity token: 16 to 400 hex characters.
    public static func normalizeLiveActivityToken(_ token: String) throws -> String {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let hex = CharacterSet(charactersIn: "0123456789abcdef")
        guard liveActivityTokenLength.contains(token.unicodeScalars.count),
              token.unicodeScalars.allSatisfy({ hex.contains($0) }) else {
            throw PusheeError.invalidArgument("Live Activity token must be 16 to 400 hex characters")
        }
        return token
    }
}
