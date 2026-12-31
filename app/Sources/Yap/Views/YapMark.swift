import AppKit
import SwiftUI

/// The Yap mark: a waveform whose five bars spell a Y. At rest it is the logo.
/// While Yap hears or speaks, the bars leave the Y and move as sound, then settle
/// back into it, so the logo itself says what Yap is doing.
///
/// This file owns the geometry. `scripts/make_icon.swift` and `docs/yap-how.svg`
/// repeat it; `--selftest` checks the icon script's copy.
enum MarkBars {
    /// Top and bottom of each bar in a unit square, y down.
    static let y: [(top: CGFloat, bottom: CGFloat)] =
        [(0.00, 0.42), (0.17, 0.66), (0.38, 1.00), (0.17, 0.66), (0.00, 0.42)]
    /// The same bars as a wave: heights around the middle.
    static let wave: [CGFloat] = [0.36, 0.68, 1.00, 0.68, 0.36]
    static let width: CGFloat = 0.152

    static func rect(_ i: Int, in box: CGRect, waving: Bool) -> CGRect {
        let side = min(box.width, box.height)
        let x = box.midX - side / 2 + CGFloat(i) * (1 - width) / 4 * side
        let (top, bottom) = waving ? (0.5 - wave[i] / 2, 0.5 + wave[i] / 2) : y[i]
        return CGRect(x: x, y: box.midY - side / 2 + top * side, width: width * side, height: (bottom - top) * side)
    }
}

/// The mark as a still shape. `wave` 0 is the Y, 1 the waveform; it animates.
struct MarkShape: Shape {
    var wave: CGFloat = 0
    var animatableData: CGFloat { get { wave } set { wave = newValue } }
    func path(in box: CGRect) -> Path {
        var p = Path()
        for i in MarkBars.y.indices {
            let a = MarkBars.rect(i, in: box, waving: false), b = MarkBars.rect(i, in: box, waving: true)
            let r = CGRect(x: a.minX, y: a.minY + (b.minY - a.minY) * wave, width: a.width,
                           height: a.height + (b.height - a.height) * wave)
            p.addRoundedRect(in: r, cornerSize: CGSize(width: r.width / 2, height: r.width / 2))
        }
        return p
    }
}

/// What the bars are doing. Sound comes in from the edges when Yap hears, and
/// goes out from the middle when it speaks.
enum MarkMotion: Equatable { case still, hearing, speaking }

/// The mark, still or moving. A fixed square, so it can never resize the menu.
struct YapMark: View {
    var size: CGFloat
    var motion: MarkMotion = .still
    var color: Color = .primary
    /// The live loudness, 0...1. With it the bars follow the real sound.
    var level: (@MainActor () -> CGFloat)? = nil

    var body: some View {
        ZStack {
            if motion == .still {
                MarkShape().fill(color)
            } else {
                MovingBars(motion: motion, color: NSColor(color), level: level)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The moving bars, as Core Animation layers: the loop runs in the render server
/// and costs the app nothing, where a SwiftUI repeating animation would redraw on
/// the main thread every frame (AGENTS.md, "Menu-bar UI").
private struct MovingBars: NSViewRepresentable {
    let motion: MarkMotion
    let color: NSColor
    let level: (@MainActor () -> CGFloat)?

    func makeNSView(context: Context) -> BarsView { BarsView() }
    func updateNSView(_ v: BarsView, context: Context) { v.set(motion: motion, color: color, level: level) }
    static func dismantleNSView(_ v: BarsView, coordinator: ()) { v.stop() }

    @MainActor final class BarsView: NSView {
        private let bars = MarkBars.y.map { _ in CALayer() }
        private var motion = MarkMotion.still
        private var color = NSColor.labelColor
        private var level: (@MainActor () -> CGFloat)?
        private var timer: Timer?
        private var smooth: CGFloat = 0

        override var isFlipped: Bool { true }
        override init(frame: NSRect) {
            super.init(frame: frame)
            wantsLayer = true
            bars.forEach { layer?.addSublayer($0) }
        }
        required init?(coder: NSCoder) { nil }

        func set(motion: MarkMotion, color: NSColor, level: (@MainActor () -> CGFloat)?) {
            let same = self.motion == motion && self.color == color && (self.level == nil) == (level == nil)
            (self.motion, self.color, self.level) = (motion, color, level)
            if !same { restart() }
        }
        func stop() { timer?.invalidate(); timer = nil; bars.forEach { $0.removeAllAnimations() } }

        override func layout() { super.layout(); restart() }
        override func viewDidMoveToWindow() { super.viewDidMoveToWindow(); window == nil ? stop() : restart() }
        override func viewDidChangeEffectiveAppearance() { super.viewDidChangeEffectiveAppearance(); restart() }

        private func restart() {
            stop()
            guard window != nil, bounds.width > 0 else { return }
            CATransaction.begin(); CATransaction.setDisableActions(true)
            effectiveAppearance.performAsCurrentDrawingAppearance {
                for (i, b) in bars.enumerated() {
                    let r = MarkBars.rect(i, in: bounds, waving: true)
                    b.bounds = CGRect(origin: .zero, size: r.size)
                    b.position = CGPoint(x: r.midX, y: r.midY)
                    b.cornerRadius = r.width / 2
                    b.backgroundColor = color.cgColor
                }
            }
            CATransaction.commit()
            guard !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            if level != nil {
                let t = Timer(timeInterval: 1 / 15, repeats: true) { [weak self] _ in
                    MainActor.assumeIsolated { self?.follow() }
                }
                RunLoop.main.add(t, forMode: .common)
                timer = t
            } else { loop() }
        }

        /// Each bar swells in turn: from the edges in, or from the middle out.
        private func loop() {
            let side = min(bounds.width, bounds.height), low = MarkBars.width * side
            let now = CACurrentMediaTime()
            for (i, b) in bars.enumerated() {
                let full = MarkBars.wave[i] * side, fromMiddle = Double(abs(i - 2))
                let a = CAKeyframeAnimation(keyPath: "bounds.size.height")
                a.values = [full, max(low, full * 0.35), full * 0.85, max(low, full * 0.5), full]
                a.keyTimes = [0, 0.28, 0.52, 0.76, 1]
                a.timingFunctions = Array(repeating: CAMediaTimingFunction(name: .easeInEaseOut), count: 4)
                a.duration = 1.1
                a.repeatCount = .infinity
                a.beginTime = now - 1.1 + 0.13 * (motion == .hearing ? 2 - fromMiddle : fromMiddle)
                b.add(a, forKey: "wave")
            }
        }

        /// The bars as a meter: they rise with the voice and rest as dots.
        private func follow() {
            guard let level else { return }
            let to = level()
            smooth += (to - smooth) * (to > smooth ? 0.7 : 0.3)   // up fast, down slowly
            let side = min(bounds.width, bounds.height), low = MarkBars.width * side
            CATransaction.begin(); CATransaction.setAnimationDuration(1 / 15)
            for (i, b) in bars.enumerated() {
                let wobble = 0.8 + 0.2 * CGFloat(sin(CACurrentMediaTime() * 9 + Double(i) * 1.9))
                b.bounds.size.height = max(low, MarkBars.wave[i] * side * smooth * wobble)
            }
            CATransaction.commit()
        }

        /// `cacheDisplay` (the `--uishot` images) skips layers, so draw the wave there.
        override func draw(_ dirty: NSRect) {
            guard NSGraphicsContext.current?.isDrawingToScreen == false else { return }
            color.setFill()
            for i in bars.indices {
                let r = MarkBars.rect(i, in: bounds, waving: true)
                NSBezierPath(roundedRect: r, xRadius: r.width / 2, yRadius: r.width / 2).fill()
            }
        }
    }
}

/// The menu-bar icon: the mark, with a small change of shape for each state.
/// Template images, so macOS colours them for the menu bar.
enum MenuBarIcon {
    enum Look: CaseIterable { case rest, wave, paused }
    private static let images = Dictionary(uniqueKeysWithValues: Look.allCases.map { ($0, draw($0)) })
    static func image(_ look: Look) -> NSImage { images[look]! }

    private static func draw(_ look: Look) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let img = NSImage(size: size, flipped: true) { box in
            NSColor.black.setFill()
            if look == .paused {
                for x in [5.0, 10.5] {
                    NSBezierPath(roundedRect: NSRect(x: x, y: 3, width: 2.6, height: 12), xRadius: 1.3, yRadius: 1.3).fill()
                }
                return true
            }
            for i in MarkBars.y.indices {
                let r = MarkBars.rect(i, in: box.insetBy(dx: 2, dy: 2), waving: look == .wave)
                NSBezierPath(roundedRect: r, xRadius: r.width / 2, yRadius: r.width / 2).fill()
            }
            return true
        }
        img.isTemplate = true
        img.accessibilityDescription = "Yap"
        return img
    }
}

/// What each half does, as a picture: Ears turns sound into text, Voice turns
/// highlighted text into sound. Plays once when it appears and again on hover;
/// its last frame is the whole picture, so it reads without moving.
struct FlowPicture: View {
    let half: MenuTab
    @State private var t: CGFloat = 1
    @Environment(\.accessibilityReduceMotion) private var still

    var body: some View {
        HStack(spacing: 12) {
            if half == .ears { bars; arrow; lines } else { lines; arrow; bars }
        }
        .frame(width: 132, height: 34)
        .contentShape(Rectangle())
        .onAppear(perform: play)
        .onHover { if $0 { play() } }
        .accessibilityHidden(true)
    }

    private func play() {
        guard !still else { return }
        var none = Transaction(); none.disablesAnimations = true
        withTransaction(none) { t = 0 }
        DispatchQueue.main.async { withAnimation(.easeInOut(duration: 1.3)) { t = 1 } }
    }

    private var bars: some View {
        MarkShape(wave: 1).fill(.primary)
            .frame(width: 28, height: 28)
            .scaleEffect(y: half == .voice ? max(0.18, min(1, t * 2 - 1)) : 1)
    }
    private var arrow: some View {
        Image(systemName: "arrow.right").font(.system(size: 11, weight: .bold)).foregroundStyle(.secondary)
    }
    /// Two lines of text: typed out for Ears, marked over for Voice.
    private var lines: some View {
        VStack(alignment: .leading, spacing: 5) {
            line(width: 52, from: 0)
            line(width: 36, from: 0.5)
        }
        .frame(width: 58, alignment: .leading)
    }
    private func line(width: CGFloat, from start: CGFloat) -> some View {
        let done = min(1, max(0, (t * (half == .ears ? 1 : 2) - start) * 2))
        return ZStack(alignment: .leading) {
            if half == .voice {
                RoundedRectangle(cornerRadius: 3).fill(Brand.marker).frame(width: (width + 6) * done, height: 13)
            }
            Capsule().fill(half == .voice && done > 0.5 ? Brand.ink : Color.primary)
                .frame(width: half == .ears ? width * done : width, height: 4)
                .padding(.leading, half == .voice ? 3 : 0)
        }
        .frame(width: 58, height: 13, alignment: .leading)
    }
}
