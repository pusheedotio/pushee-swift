import Foundation

/// Finds the APNs environment of the running build from its provisioning profile.
///
/// `embedded.mobileprovision` is a signed (CMS) container with a plain XML plist inside. Its
/// `Entitlements.aps-environment` is `development` for Xcode debug runs and development/ad-hoc-dev
/// profiles and `production` for distribution profiles. App Store builds have no embedded profile and
/// always use production. **Unverified on a device**; override with `PusheeOptions.apnsEnvironment`
/// when in doubt.
public enum APNsEnvironmentDetector {
    public static func detect(bundle: Bundle = .main) -> APNsEnvironment {
        if let path = bundle.path(forResource: "embedded", ofType: "mobileprovision"),
           let data = FileManager.default.contents(atPath: path) {
            return environment(fromProvisioningProfile: data) ?? .production
        }
        #if targetEnvironment(simulator)
        return .sandbox
        #else
        return .production
        #endif
    }

    /// Reads `aps-environment` from the profile data. Nil when the profile has no push entitlement.
    public static func environment(fromProvisioningProfile data: Data) -> APNsEnvironment? {
        guard let text = String(data: data, encoding: .isoLatin1),
              let start = text.range(of: "<?xml"),
              let end = text.range(of: "</plist>", range: start.upperBound..<text.endIndex) else {
            return nil
        }
        let xml = String(text[start.lowerBound..<end.upperBound])
        guard let plistData = xml.data(using: .isoLatin1),
              let plist = try? PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let value = entitlements["aps-environment"] as? String else {
            return nil
        }
        return value == "development" ? .sandbox : .production
    }
}
