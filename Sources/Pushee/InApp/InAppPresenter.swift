#if canImport(UIKit) && os(iOS)
import SwiftUI
import UIKit

/// Shows a message in its own window above the app's windows. Banners let touches outside them pass through
/// to the app; the other layouts cover the screen.
@MainActor
final class UIKitInAppPresenter: InAppPresenter {
    private var window: InAppPassThroughWindow?

    nonisolated init() {}

    func present(_ message: InAppMessage, interaction: InAppInteraction) async -> Bool {
        guard window == nil, let scene = Self.activeScene() else { return false }
        let window = InAppPassThroughWindow(windowScene: scene)
        window.windowLevel = UIWindow.Level.alert - 1
        window.backgroundColor = .clear
        // A banner is interactive only where it is drawn (reported by the view once laid out).
        window.interactiveFrame = message.content.layout.isBanner ? .zero : nil
        let view = InAppMessageView(message: message, interaction: interaction) { [weak window] frame in
            window?.interactiveFrame = frame
        }
        let host = UIHostingController(rootView: view)
        host.view.backgroundColor = .clear
        window.rootViewController = host
        window.isHidden = false
        self.window = window
        UIAccessibility.post(notification: .screenChanged, argument: host.view)
        return true
    }

    func dismiss() async {
        guard let window else { return }
        self.window = nil
        UIView.animate(withDuration: 0.2, animations: { window.alpha = 0 }, completion: { _ in
            window.isHidden = true
            window.rootViewController = nil
        })
    }

    private static func activeScene() -> UIWindowScene? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        return scenes.first { $0.activationState == .foregroundActive }
    }
}

/// Touches outside `interactiveFrame` go to the windows below.
final class InAppPassThroughWindow: UIWindow {
    /// In window coordinates. Nil: the whole window is interactive.
    var interactiveFrame: CGRect?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        if let frame = interactiveFrame, !frame.contains(point) { return nil }
        return super.hitTest(point, with: event)
    }
}
#endif
