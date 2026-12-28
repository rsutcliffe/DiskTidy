// Draws the Disk Tidy icon and writes Resources/AppIcon.icns. Run: swift Tools/make-icon.swift
import AppKit

func render(_ px: Int) -> Data {
    let s = CGFloat(px)
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    // macOS icon grid: artwork fills 824/1024 of the canvas.
    let art = NSRect(x: s * 0.0977, y: s * 0.0977, width: s * 0.8047, height: s * 0.8047)
    let tile = NSBezierPath(roundedRect: art, xRadius: art.width * 0.2237, yRadius: art.width * 0.2237)
    NSGradient(colors: [NSColor(red: 0.20, green: 0.62, blue: 0.95, alpha: 1),
                        NSColor(red: 0.08, green: 0.22, blue: 0.62, alpha: 1)])!.draw(in: tile, angle: -90)

    let c = NSPoint(x: art.midX, y: art.midY)
    let r = art.width * 0.32
    // Disk with a slice removed, like a usage chart.
    let disk = NSBezierPath()
    disk.move(to: c)
    disk.appendArc(withCenter: c, radius: r, startAngle: 60, endAngle: 360, clockwise: false)
    disk.close()
    NSColor.white.setFill(); disk.fill()
    // Slice, pulled out and tinted.
    let off = r * 0.12
    let sc = NSPoint(x: c.x + off * cos(30 * .pi / 180), y: c.y + off * sin(30 * .pi / 180))
    let slice = NSBezierPath()
    slice.move(to: sc)
    slice.appendArc(withCenter: sc, radius: r, startAngle: 0, endAngle: 60, clockwise: false)
    slice.close()
    NSColor(red: 1, green: 0.78, blue: 0.25, alpha: 1).setFill(); slice.fill()
    // Hub.
    NSColor(red: 0.08, green: 0.22, blue: 0.62, alpha: 1).setFill()
    NSBezierPath(ovalIn: NSRect(x: c.x - r * 0.16, y: c.y - r * 0.16, width: r * 0.32, height: r * 0.32)).fill()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let set = "build/AppIcon.iconset"
try? FileManager.default.removeItem(atPath: set)
try FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
for base in [16, 32, 128, 256, 512] {
    try render(base).write(to: URL(fileURLWithPath: "\(set)/icon_\(base)x\(base).png"))
    try render(base * 2).write(to: URL(fileURLWithPath: "\(set)/icon_\(base)x\(base)@2x.png"))
}
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set, "-o", "Resources/AppIcon.icns"]
try p.run(); p.waitUntilExit()
exit(p.terminationStatus)
