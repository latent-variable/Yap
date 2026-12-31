#!/usr/bin/env swift
// Renders Yap's app icon to app/Resources/AppIcon.icns's iconset, a 1024 preview
// PNG, and the README's docs/yap-icon.png.
//
// The mark is a waveform whose five bars spell a Y. Flat ink on highlighter
// yellow: Yap reads what you highlight. The same bars, moving, are the app's
// "listening" and "speaking" (app/Sources/Yap/Views/YapMark.swift, which owns the
// numbers; `--selftest` checks that this copy agrees).
// Run: swift scripts/make_icon.swift
import AppKit

let repoRoot = URL(fileURLWithPath: CommandLine.arguments.first ?? "")
    .deletingLastPathComponent().deletingLastPathComponent()
let resDir = repoRoot.appending(path: "app/Resources")
let iconset = repoRoot.appending(path: "dist/AppIcon.iconset")
try? FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)

let bars: [(top: CGFloat, bottom: CGFloat)] = [(0.00, 0.42), (0.17, 0.66), (0.38, 1.00), (0.17, 0.66), (0.00, 0.42)]
let barWidth: CGFloat = 0.152
let marker = NSColor(srgbRed: 1.0, green: 0.851, blue: 0.180, alpha: 1)   // #FFD92E
let ink = NSColor(srgbRed: 0.078, green: 0.082, blue: 0.094, alpha: 1)    // #141518

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let ctx = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = ctx
    let cg = ctx.cgContext

    // Apple icon grid: shape ~824/1024 of canvas, corner radius ~22.37% of shape.
    let margin = s * (100.0 / 1024.0)
    let rect = NSRect(x: margin, y: margin, width: s - 2 * margin, height: s - 2 * margin)
    let shape = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.2237, yRadius: rect.width * 0.2237)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -s * 0.010), blur: s * 0.024,
                 color: NSColor(white: 0, alpha: 0.26).cgColor)
    marker.setFill(); shape.fill()
    cg.restoreGState()

    // Small sizes get a larger mark, so the bars stay apart in a Finder list.
    let side = rect.width * (px <= 32 ? 0.68 : 0.56)
    let x0 = rect.midX - side / 2, y1 = rect.midY + side / 2
    let step = (1 - barWidth) / CGFloat(bars.count - 1)
    ink.setFill()
    for (i, b) in bars.enumerated() {
        let r = NSRect(x: x0 + CGFloat(i) * step * side, y: y1 - b.bottom * side,
                       width: barWidth * side, height: (b.bottom - b.top) * side)
        NSBezierPath(roundedRect: r, xRadius: r.width / 2, yRadius: r.width / 2).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let members: [(String, Int)] = [
    ("icon_16x16", 16), ("icon_16x16@2x", 32),
    ("icon_32x32", 32), ("icon_32x32@2x", 64),
    ("icon_128x128", 128), ("icon_128x128@2x", 256),
    ("icon_256x256", 256), ("icon_256x256@2x", 512),
    ("icon_512x512", 512), ("icon_512x512@2x", 1024),
]
for (name, px) in members {
    try! render(px).write(to: iconset.appending(path: "\(name).png"))
}
try! render(1024).write(to: resDir.appending(path: "icon-1024.png"))
try! render(512).write(to: repoRoot.appending(path: "docs/yap-icon.png"))
print("rendered iconset, icon-1024.png and docs/yap-icon.png")
