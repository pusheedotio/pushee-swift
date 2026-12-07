#if canImport(UIKit) && os(iOS)
import SwiftUI

/// The five layouts: `modal`, `card` (over a dimmed overlay), `fullscreen`, `banner_top`, `banner_bottom`.
struct InAppMessageView: View {
    let message: InAppMessage
    let interaction: InAppInteraction
    /// Reports where a banner is drawn (window coordinates), so touches elsewhere pass through.
    let reportFrame: (CGRect) -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var appeared = false

    private var content: InAppContent { message.content }

    private var colors: InAppColors {
        colorScheme == .dark ? (content.darkColors ?? content.colors) : content.colors
    }

    var body: some View {
        Group {
            switch content.layout {
            case .modal: modal
            case .card: card
            case .fullscreen: fullscreen
            case .bannerTop, .bannerBottom: banner
            }
        }
        .onAppear { withAnimation(.easeOut(duration: 0.25)) { appeared = true } }
    }

    // MARK: Layouts

    private var modal: some View {
        ZStack {
            overlay
            VStack(spacing: 16) {
                image(maxHeight: 180)
                texts(alignment: .center)
                buttons(vertical: content.buttons.count > 2)
            }
            .padding(24)
            .frame(maxWidth: 360)
            .background(color(colors.background))
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .overlay(alignment: .topTrailing) { closeButton }
            .shadow(color: .black.opacity(0.2), radius: 24, y: 8)
            .padding(24)
            .scaleEffect(appeared ? 1 : 0.92)
            .opacity(appeared ? 1 : 0)
            .accessibilityAddTraits(.isModal)
        }
    }

    private var card: some View {
        ZStack(alignment: .bottom) {
            overlay
            VStack(alignment: .leading, spacing: 16) {
                image(maxHeight: 200)
                texts(alignment: .leading)
                buttons(vertical: true)
            }
            .padding(20)
            .frame(maxWidth: 480)
            .background(color(colors.background))
            .clipShape(RoundedRectangle(cornerRadius: 24, style: .continuous))
            .overlay(alignment: .topTrailing) { closeButton }
            .shadow(color: .black.opacity(0.2), radius: 24, y: 8)
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
            .offset(y: appeared ? 0 : 40)
            .opacity(appeared ? 1 : 0)
            .accessibilityAddTraits(.isModal)
        }
    }

    private var fullscreen: some View {
        ZStack(alignment: .topTrailing) {
            color(colors.background).ignoresSafeArea()
            VStack(spacing: 24) {
                Spacer(minLength: 0)
                image(maxHeight: 320)
                texts(alignment: .center)
                Spacer(minLength: 0)
                buttons(vertical: true)
            }
            .padding(24)
            closeButton
        }
        .opacity(appeared ? 1 : 0)
        .accessibilityAddTraits(.isModal)
    }

    private var banner: some View {
        let top = content.layout == .bannerTop
        return VStack(spacing: 0) {
            if !top { Spacer(minLength: 0) }
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .top, spacing: 12) {
                    if let url = content.imageURL {
                        AsyncImage(url: url) { image in
                            image.resizable().scaledToFill()
                        } placeholder: {
                            color(colors.text).opacity(0.08)
                        }
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                        .accessibilityHidden(true)
                    }
                    texts(alignment: .leading)
                    if content.closeButton { closeIcon.padding(.top, -4).padding(.trailing, -4) }
                }
                if !content.buttons.isEmpty { buttons(vertical: false) }
            }
            .padding(16)
            .background(color(colors.background))
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 16, y: top ? 6 : -2)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(GeometryReader { proxy in
                Color.clear.preference(key: InAppFramePreference.self, value: proxy.frame(in: .global))
            })
            .offset(y: appeared ? 0 : (top ? -160 : 160))
            .gesture(DragGesture(minimumDistance: 10).onEnded { value in
                let distance = value.translation.height
                if top ? distance < -30 : distance > 30 { interaction.dismissed() }
            })
            if top { Spacer(minLength: 0) }
        }
        .onPreferenceChange(InAppFramePreference.self) { frame in reportFrame(frame) }
        .task {
            guard let seconds = content.dismissAfterSeconds else { return }
            try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            if !Task.isCancelled { interaction.dismissed() }
        }
    }

    // MARK: Parts

    private var overlay: some View {
        color(colors.overlay)
            .ignoresSafeArea()
            .opacity(appeared ? 1 : 0)
            .contentShape(Rectangle())
            .onTapGesture { interaction.dismissed() }
            .accessibilityHidden(true)
    }

    @ViewBuilder
    private func image(maxHeight: CGFloat) -> some View {
        if let url = content.imageURL {
            AsyncImage(url: url) { image in
                image.resizable().scaledToFit()
            } placeholder: {
                color(colors.text).opacity(0.06).frame(height: maxHeight * 0.6)
            }
            .frame(maxHeight: maxHeight)
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
            .accessibilityHidden(true)
        }
    }

    private func texts(alignment: HorizontalAlignment) -> some View {
        let textAlignment: TextAlignment = alignment == .center ? .center : .leading
        return VStack(alignment: alignment, spacing: 6) {
            if let title = content.title {
                Text(title)
                    .font(.headline)
                    .multilineTextAlignment(textAlignment)
                    .accessibilityAddTraits(.isHeader)
            }
            if let body = content.body {
                Text(body)
                    .font(.subheadline)
                    .multilineTextAlignment(textAlignment)
                    .opacity(0.85)
            }
        }
        .foregroundColor(color(colors.text))
        .frame(maxWidth: .infinity, alignment: Alignment(horizontal: alignment, vertical: .center))
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func buttons(vertical: Bool) -> some View {
        if content.buttons.isEmpty {
            EmptyView()
        } else if vertical {
            VStack(spacing: 8) { buttonList }
        } else {
            HStack(spacing: 8) { buttonList }
        }
    }

    private var buttonList: some View {
        ForEach(content.buttons, id: \.id) { button in
            Button { interaction.buttonTapped(button) } label: {
                Text(button.label)
                    .font(.body.weight(.semibold))
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, minHeight: 44)
                    .padding(.horizontal, 12)
            }
            .buttonStyle(InAppButtonStyle(style: button.style, colors: colors))
        }
    }

    @ViewBuilder
    private var closeButton: some View {
        if content.closeButton { closeIcon.padding(8) }
    }

    private var closeIcon: some View {
        Button { interaction.dismissed() } label: {
            Image(systemName: "xmark")
                .font(.system(size: 13, weight: .bold))
                .foregroundColor(color(colors.text).opacity(0.7))
                .frame(width: 30, height: 30)
                .background(Circle().fill(color(colors.text).opacity(0.08)))
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text("Close"))
    }

    private func color(_ value: InAppColor) -> Color {
        Color(.sRGB, red: value.red, green: value.green, blue: value.blue, opacity: value.alpha)
    }
}

private struct InAppButtonStyle: ButtonStyle {
    let style: InAppButton.Style
    let colors: InAppColors

    func makeBody(configuration: Configuration) -> some View {
        let accent = Color(.sRGB, red: colors.buttonBackground.red, green: colors.buttonBackground.green, blue: colors.buttonBackground.blue, opacity: colors.buttonBackground.alpha)
        let label = Color(.sRGB, red: colors.buttonText.red, green: colors.buttonText.green, blue: colors.buttonText.blue, opacity: colors.buttonText.alpha)
        return configuration.label
            .foregroundColor(style == .primary ? label : accent)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(style == .primary ? accent : Color.clear)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .stroke(accent, lineWidth: style == .primary ? 0 : 1.5)
            )
            .opacity(configuration.isPressed ? 0.75 : 1)
    }
}

private struct InAppFramePreference: PreferenceKey {
    static var defaultValue: CGRect = .zero
    static func reduce(value: inout CGRect, nextValue: () -> CGRect) { value = nextValue() }
}
#endif
