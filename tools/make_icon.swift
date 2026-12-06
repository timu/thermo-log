// Draws the Thermo Log app icon and writes app/AppIcon.icns and docs/icon.png.
// Run from the repo root: swift tools/make_icon.swift
// No SF Symbols are used (Apple's licence doesn't allow them in app icons).
import AppKit

func hex(_ v: UInt32, _ a: CGFloat = 1) -> NSColor {
    NSColor(srgbRed: CGFloat(v >> 16 & 255) / 255, green: CGFloat(v >> 8 & 255) / 255,
            blue: CGFloat(v & 255) / 255, alpha: a)
}

func draw(_ size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let ctx = NSGraphicsContext.current!.cgContext
    ctx.scaleBy(x: CGFloat(size) / 1024, y: CGFloat(size) / 1024)

    // Background tile on Apple's macOS icon grid: 824 pt square, 100 pt margin
    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 185, yRadius: 185)
    NSGraphicsContext.saveGraphicsState()
    let shadow = NSShadow(); shadow.shadowColor = hex(0, 0.3); shadow.shadowBlurRadius = 24
    shadow.shadowOffset = NSSize(width: 0, height: -10); shadow.set()
    hex(0x1F6FD1).setFill(); tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: hex(0x6EC1FF), ending: hex(0x1A5DC4))!.draw(in: tile, angle: -90)

    // Thermometer: glass tube with a bulb
    let tubeX: CGFloat = 400, tubeW: CGFloat = 150
    let bulbC = NSPoint(x: tubeX + tubeW / 2, y: 330), bulbR: CGFloat = 125
    let glass = NSBezierPath(roundedRect: NSRect(x: tubeX, y: 330, width: tubeW, height: 480), xRadius: tubeW / 2, yRadius: tubeW / 2)
    glass.append(NSBezierPath(ovalIn: NSRect(x: bulbC.x - bulbR, y: bulbC.y - bulbR, width: bulbR * 2, height: bulbR * 2)))
    NSGraphicsContext.saveGraphicsState()
    let gs = NSShadow(); gs.shadowColor = hex(0x0B2F66, 0.45); gs.shadowBlurRadius = 30
    gs.shadowOffset = NSSize(width: 0, height: -14); gs.set()
    hex(0xFFFFFF).setFill(); glass.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: hex(0xFFFFFF), ending: hex(0xE4EEF9))!.draw(in: glass, angle: -90)

    // Mercury
    let mercury = hex(0xF0523A)
    mercury.setFill()
    let innerR: CGFloat = 88
    NSBezierPath(ovalIn: NSRect(x: bulbC.x - innerR, y: bulbC.y - innerR, width: innerR * 2, height: innerR * 2)).fill()
    let colW: CGFloat = 62
    NSBezierPath(roundedRect: NSRect(x: bulbC.x - colW / 2, y: bulbC.y, width: colW, height: 360), xRadius: colW / 2, yRadius: colW / 2).fill()
    hex(0xFFFFFF, 0.35).setFill()   // highlight on the bulb
    NSBezierPath(ovalIn: NSRect(x: bulbC.x - 52, y: bulbC.y + 8, width: 40, height: 40)).fill()

    // Scale marks
    hex(0x9FB6D3).setFill()
    for (i, y) in stride(from: 470.0, through: 740.0, by: 54.0).enumerated() {
        let w: CGFloat = i % 2 == 0 ? 34 : 22
        NSBezierPath(roundedRect: NSRect(x: tubeX + tubeW - 6 - w, y: y, width: w, height: 12), xRadius: 6, yRadius: 6).fill()
    }

    // Humidity drop
    let dc = NSPoint(x: 700, y: 400), dr: CGFloat = 78
    let drop = NSBezierPath()
    drop.move(to: NSPoint(x: dc.x, y: dc.y + dr * 2.25))
    drop.curve(to: NSPoint(x: dc.x + dr, y: dc.y), controlPoint1: NSPoint(x: dc.x + dr * 0.35, y: dc.y + dr * 1.55),
               controlPoint2: NSPoint(x: dc.x + dr, y: dc.y + dr * 0.75))
    drop.appendArc(withCenter: dc, radius: dr, startAngle: 0, endAngle: 180, clockwise: true)
    drop.curve(to: NSPoint(x: dc.x, y: dc.y + dr * 2.25), controlPoint1: NSPoint(x: dc.x - dr, y: dc.y + dr * 0.75),
               controlPoint2: NSPoint(x: dc.x - dr * 0.35, y: dc.y + dr * 1.55))
    drop.close()
    NSGraphicsContext.saveGraphicsState()
    let ds = NSShadow(); ds.shadowColor = hex(0x0B2F66, 0.4); ds.shadowBlurRadius = 22
    ds.shadowOffset = NSSize(width: 0, height: -10); ds.set()
    hex(0xFFFFFF).setFill(); drop.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: hex(0xBFE6FF), ending: hex(0x3B9BF0))!.draw(in: drop, angle: -90)
    hex(0xFFFFFF, 0.55).setFill()
    NSBezierPath(ovalIn: NSRect(x: dc.x - 44, y: dc.y + 6, width: 26, height: 40)).fill()

    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}

let fm = FileManager.default
let set = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("ThermoLogIcon.iconset")
try? fm.removeItem(at: set)
try! fm.createDirectory(at: set, withIntermediateDirectories: true)
for s in [16, 32, 128, 256, 512] {
    try! draw(s).write(to: set.appendingPathComponent("icon_\(s)x\(s).png"))
    try! draw(s * 2).write(to: set.appendingPathComponent("icon_\(s)x\(s)@2x.png"))
}
try? fm.createDirectory(atPath: "docs", withIntermediateDirectories: true)
try! draw(1024).write(to: URL(fileURLWithPath: "docs/icon.png"))
let p = Process()
p.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
p.arguments = ["-c", "icns", set.path, "-o", "app/AppIcon.icns"]
try! p.run(); p.waitUntilExit()
print(p.terminationStatus == 0 ? "wrote app/AppIcon.icns and docs/icon.png" : "iconutil failed")
