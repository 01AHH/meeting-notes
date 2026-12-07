// Generates resources/AppIcon.icns and resources/AppIcon-1024.png: a note page with
// an amber voice waveform on the app's dark stage, plus a microphone badge.
// Matches the in-app LiveWall look (dark stage, amber highlights).
// Usage: swift scripts/make-icon.swift
import AppKit

let projectRoot = URL(fileURLWithPath: CommandLine.arguments.first ?? ".")
    .deletingLastPathComponent()  // scripts/
    .deletingLastPathComponent()  // project root
let resources = projectRoot.appendingPathComponent("resources")
let iconsetURL = resources.appendingPathComponent("AppIcon.iconset")
let icnsURL = resources.appendingPathComponent("AppIcon.icns")
let previewURL = resources.appendingPathComponent("AppIcon-1024.png")

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
            blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

func whiteSymbol(_ name: String, pointSize: CGFloat) -> NSImage? {
    let config = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .semibold)
    guard let symbol = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return nil }
    let tinted = NSImage(size: symbol.size)
    tinted.lockFocus()
    symbol.draw(in: NSRect(origin: .zero, size: symbol.size))
    NSColor.white.set()
    NSRect(origin: .zero, size: symbol.size).fill(using: .sourceAtop)
    tinted.unlockFocus()
    return tinted
}

// Drawn on a 1024-point grid and scaled to each size.
func renderIcon(pixels: Int) -> NSImage {
    let size = CGFloat(pixels)
    let image = NSImage(size: NSSize(width: size, height: size))
    image.lockFocus()
    let transform = NSAffineTransform()
    transform.scale(by: size / 1024)
    transform.concat()
    let cg = NSGraphicsContext.current!.cgContext

    // Dark stage tile on Apple's macOS icon grid (824pt body, 100pt inset) with a soft amber glow.
    let tileRect = NSRect(x: 100, y: 100, width: 824, height: 824)
    let tile = NSBezierPath(roundedRect: tileRect, xRadius: 185, yRadius: 185)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: NSColor.black.withAlphaComponent(0.35).cgColor)
    color(0x111827).setFill()
    tile.fill()
    cg.restoreGState()
    NSGradient(starting: color(0x2A2A35), ending: color(0x0B0B10))!.draw(in: tile, angle: -90)
    cg.saveGState()
    tile.addClip()
    NSGradient(starting: color(0xF59E0B, 0.35), ending: color(0xF59E0B, 0))!
        .draw(fromCenter: NSPoint(x: 512, y: 760), radius: 0, toCenter: NSPoint(x: 512, y: 760), radius: 520, options: [])
    cg.restoreGState()

    // Paper page.
    let page = NSRect(x: 250, y: 200, width: 500, height: 630)
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -16), blur: 34, color: NSColor.black.withAlphaComponent(0.45).cgColor)
    color(0xFFFCF4).setFill()
    NSBezierPath(roundedRect: page, xRadius: 44, yRadius: 44).fill()
    cg.restoreGState()

    // Amber waveform across the top of the page.
    let bars: [CGFloat] = [0.30, 0.55, 0.85, 1.0, 0.65, 0.9, 0.5, 0.75, 0.40]
    let barWidth: CGFloat = 26, gap: CGFloat = 20, maxHeight: CGFloat = 180
    let waveWidth = CGFloat(bars.count) * barWidth + CGFloat(bars.count - 1) * gap
    let waveCenterY = page.maxY - 150
    var x = page.midX - waveWidth / 2
    let amber = NSGradient(starting: color(0xFBBF24), ending: color(0xEA580C))!
    for level in bars {
        let h = max(barWidth, maxHeight * level)
        amber.draw(in: NSBezierPath(roundedRect: NSRect(x: x, y: waveCenterY - h / 2, width: barWidth, height: h),
                                    xRadius: barWidth / 2, yRadius: barWidth / 2), angle: -90)
        x += barWidth + gap
    }

    // Note lines.
    color(0xCBD5E1).setFill()
    var y = page.maxY - 340
    for width: CGFloat in [376, 376, 300, 200] {
        NSBezierPath(roundedRect: NSRect(x: page.minX + 62, y: y, width: width, height: 26), xRadius: 13, yRadius: 13).fill()
        y -= 66
    }

    // Recording badge: microphone in an amber disc with a dark ring.
    let center = NSPoint(x: 752, y: 252), radius: CGFloat = 118
    cg.saveGState()
    cg.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: NSColor.black.withAlphaComponent(0.4).cgColor)
    color(0x0B0B10).setFill()
    NSBezierPath(ovalIn: NSRect(x: center.x - radius - 14, y: center.y - radius - 14,
                                width: (radius + 14) * 2, height: (radius + 14) * 2)).fill()
    cg.restoreGState()
    amber.draw(in: NSBezierPath(ovalIn: NSRect(x: center.x - radius, y: center.y - radius, width: radius * 2, height: radius * 2)), angle: -90)
    if let mic = whiteSymbol("mic.fill", pointSize: 120) {
        let h: CGFloat = 130, w = h * mic.size.width / mic.size.height
        mic.draw(in: NSRect(x: center.x - w / 2, y: center.y - h / 2, width: w, height: h))
    }

    image.unlockFocus()
    return image
}

func writePNG(_ image: NSImage, pixels: Int, to url: URL) throws {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                               bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.size = NSSize(width: pixels, height: pixels)
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    image.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.restoreGraphicsState()
    try rep.representation(using: .png, properties: [:])!.write(to: url)
}

try? FileManager.default.removeItem(at: iconsetURL)
try FileManager.default.createDirectory(at: iconsetURL, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    for (suffix, pixels) in [("", base), ("@2x", base * 2)] {
        try writePNG(renderIcon(pixels: pixels), pixels: pixels,
                     to: iconsetURL.appendingPathComponent("icon_\(base)x\(base)\(suffix).png"))
    }
}
try writePNG(renderIcon(pixels: 1024), pixels: 1024, to: previewURL)

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconsetURL.path, "-o", icnsURL.path]
try iconutil.run()
iconutil.waitUntilExit()
try? FileManager.default.removeItem(at: iconsetURL)
print(iconutil.terminationStatus == 0 ? "Wrote \(icnsURL.path)" : "iconutil failed")
exit(iconutil.terminationStatus)
