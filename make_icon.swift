import AppKit

// Renders the app icon PNGs into the given .iconset directory:
// a teal-to-indigo squircle with two overlapping white chat bubbles.
let out = CommandLine.arguments[1]
try? FileManager.default.createDirectory(atPath: out, withIntermediateDirectories: true)

func bubble(_ rect: NSRect, tailLeft: Bool, radius: CGFloat) -> NSBezierPath {
    let p = NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius)
    let tail = NSBezierPath()
    let w = rect.width * 0.22
    if tailLeft {
        tail.move(to: NSPoint(x: rect.minX + w * 0.35, y: rect.minY + rect.height * 0.35))
        tail.line(to: NSPoint(x: rect.minX - w * 0.15, y: rect.minY - w * 0.35))
        tail.line(to: NSPoint(x: rect.minX + w * 1.25, y: rect.minY + w * 0.05))
    } else {
        tail.move(to: NSPoint(x: rect.maxX - w * 0.35, y: rect.minY + rect.height * 0.35))
        tail.line(to: NSPoint(x: rect.maxX + w * 0.15, y: rect.minY - w * 0.35))
        tail.line(to: NSPoint(x: rect.maxX - w * 1.25, y: rect.minY + w * 0.05))
    }
    tail.close()
    p.append(tail)
    return p
}

func render(_ px: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let s = CGFloat(px)
    let inset = s * 0.1
    let rect = NSRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let bg = NSBezierPath(roundedRect: rect, xRadius: rect.width * 0.225, yRadius: rect.width * 0.225)
    NSGradient(colors: [NSColor(red: 0.12, green: 0.72, blue: 0.66, alpha: 1),
                        NSColor(red: 0.27, green: 0.30, blue: 0.86, alpha: 1)])!
        .draw(in: bg, angle: -55)

    // Back bubble (translucent), front bubble (solid white with dots).
    let back = NSRect(x: s * 0.36, y: s * 0.44, width: s * 0.42, height: s * 0.30)
    NSColor(white: 1, alpha: 0.45).setFill()
    bubble(back, tailLeft: false, radius: s * 0.1).fill()

    let front = NSRect(x: s * 0.22, y: s * 0.30, width: s * 0.44, height: s * 0.31)
    NSColor.white.setFill()
    bubble(front, tailLeft: true, radius: s * 0.1).fill()

    NSColor(red: 0.22, green: 0.42, blue: 0.80, alpha: 1).setFill()
    let r = s * 0.032
    for i in -1...1 {
        let cx = front.midX + CGFloat(i) * s * 0.105
        NSBezierPath(ovalIn: NSRect(x: cx - r, y: front.midY - r, width: r * 2, height: r * 2)).fill()
    }
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

for base in [16, 32, 128, 256, 512] {
    try! render(base).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base).png"))
    try! render(base * 2).write(to: URL(fileURLWithPath: "\(out)/icon_\(base)x\(base)@2x.png"))
}
