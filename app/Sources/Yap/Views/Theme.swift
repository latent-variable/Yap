import SwiftUI

/// Yap's look in one place: the colours, and the few pieces every screen is built
/// from (the mark, the status pill, the round action button). The menu, Settings
/// and the README art all draw from these, so a colour change is one edit.
///
/// Ink, paper and one highlighter. Yap reads what you highlight, so the marker
/// yellow means one thing: the button that acts, or what is live right now.
/// Everything else is the system's own black, white and grey. No gradients.
enum Brand {
    static let marker = Color(nsColor: markerNS)          // #FFD92E
    static let ink = Color(nsColor: inkNS)                // #141518
    private static let markerNS = NSColor(srgbRed: 1.0, green: 0.851, blue: 0.180, alpha: 1)
    private static let inkNS = NSColor(srgbRed: 0.078, green: 0.082, blue: 0.094, alpha: 1)

    /// For controls, links and icons on the page itself. Yellow cannot be read on
    /// white, so in light mode this is ink.
    static let accent = Color(nsColor: NSColor(name: nil) { look in
        look.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? markerNS : inkNS
    })
    /// What sits on top of `accent`.
    static let onAccent = Color(nsColor: NSColor(name: nil) { look in
        look.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? inkNS : .white
    })

    /// Titles: San Francisco's wide cut, native and still our own.
    static func title(_ size: CGFloat, _ weight: Font.Weight = .semibold) -> Font {
        .system(size: size, weight: weight).width(.expanded)
    }
}

/// The app icon in miniature: the mark in ink on the marker tile.
struct BrandMark: View {
    var size: CGFloat = 34
    var motion: MarkMotion = .still
    var body: some View {
        RoundedRectangle(cornerRadius: size * 0.24, style: .continuous)
            .fill(Brand.marker)
            .frame(width: size, height: size)
            .overlay(YapMark(size: size * 0.56, motion: motion, color: Brand.ink))
            .accessibilityHidden(true)
    }
}

/// A small capsule saying what Yap is doing, with a coloured dot.
struct StatusPill: View {
    let text: String
    let color: Color
    var busy = false
    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: "circle.fill")
                .font(.system(size: 6))
                .foregroundStyle(color)
                .symbolEffect(.pulse, isActive: busy)
            Text(text).font(.caption.weight(.medium)).lineLimit(1)
        }
        .padding(.horizontal, 8).padding(.vertical, 3)
        .background(.primary.opacity(0.07), in: Capsule())
        .foregroundStyle(.primary)
        .accessibilityElement(children: .combine)
    }
}

/// The surface a grouped block sits on where the page needs one: a flat fill, no
/// edge line. The menu separates its parts with space and a rule instead.
struct Panel: ViewModifier {
    var radius: CGFloat = 10
    var padding: CGFloat = 12
    func body(content: Content) -> some View {
        content
            .padding(padding)
            .background(.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: radius, style: .continuous))
    }
}

extension View {
    func panel(radius: CGFloat = 10, padding: CGFloat = 12) -> some View {
        modifier(Panel(radius: radius, padding: padding))
    }
}

/// The one big round button per half: dictate, or play/pause. Ink on marker.
struct OrbButtonStyle: ButtonStyle {
    var size: CGFloat = 52
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size * 0.38, weight: .semibold))
            .foregroundStyle(Brand.ink)
            .frame(width: size, height: size)
            .background(Circle().fill(Brand.marker))
            .scaleEffect(configuration.isPressed ? 0.93 : 1)
            .opacity(enabled ? 1 : 0.45)
            .animation(.spring(response: 0.25, dampingFraction: 0.6), value: configuration.isPressed)
            .contentShape(Circle())
    }
}

/// The primary text action on a page ("Clone a voice"): ink on marker.
struct CapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.callout.weight(.semibold))
            .foregroundStyle(Brand.ink)
            .padding(.horizontal, 14).padding(.vertical, 7)
            .background(Capsule().fill(Brand.marker))
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(enabled ? 1 : 0.45)
            .animation(.spring(response: 0.25, dampingFraction: 0.7), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

/// A quiet round icon button (test voice, stop, settings).
struct GhostIconButtonStyle: ButtonStyle {
    var size: CGFloat = 28
    @Environment(\.isEnabled) private var enabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: size * 0.42, weight: .semibold))
            .frame(width: size, height: size)
            .background(Circle().fill(.primary.opacity(configuration.isPressed ? 0.16 : 0.07)))
            .foregroundStyle(enabled ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
            .contentShape(Circle())
    }
}

/// A switch with a sliding thumb: Ears / Voice in the menu, and every short choice in
/// Settings (a stock segmented control writes white on the accent, unreadable on yellow).
struct PillSwitch<T: Hashable>: View {
    @Binding var selection: T
    let options: [(value: T, title: String, icon: String?)]
    @Namespace private var thumb

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options.indices, id: \.self) { i in
                let o = options[i]
                let on = o.value == selection
                Button {
                    withAnimation(.spring(response: 0.3, dampingFraction: 0.8)) { selection = o.value }
                } label: {
                    HStack(spacing: 6) {
                        if let icon = o.icon { Image(systemName: icon) }
                        Text(o.title).lineLimit(1)
                    }
                        .font(.callout.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(height: 28)
                        .foregroundStyle(on ? AnyShapeStyle(.background) : AnyShapeStyle(.secondary))
                        .background {
                            if on {
                                Capsule().fill(.primary)
                                    .matchedGeometryEffect(id: "thumb", in: thumb)
                            }
                        }
                        .contentShape(Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(on ? .isSelected : [])
            }
        }
        .padding(3)
        .background(.primary.opacity(0.07), in: Capsule())
    }
}
