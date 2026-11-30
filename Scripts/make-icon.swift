// Draws Resources/AppIcon.icns from code.
//
// Usage: swift Scripts/make-icon.swift
//
// The app icon is a connected external drive: a white drive on a blue-teal
// squircle, with a link down to a network node. It echoes the menu-bar symbol
// (externaldrive.connected.to.line.below) so the icon and the status item read
// as the same product. Every iconset size is rendered natively from the same
// 1024-point design, then iconutil packs the .icns.
import AppKit

let designSize: CGFloat = 1024
let root = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
let output = root.appendingPathComponent("Resources/AppIcon.icns")
let iconset = FileManager.default.temporaryDirectory
    .appendingPathComponent("RemoteDrive.iconset", isDirectory: true)

/// (file name, pixels)
let variants: [(String, Int)] = [
    ("icon_16x16.png", 16),
    ("icon_16x16@2x.png", 32),
    ("icon_32x32.png", 32),
    ("icon_32x32@2x.png", 64),
    ("icon_128x128.png", 128),
    ("icon_128x128@2x.png", 256),
    ("icon_256x256.png", 256),
    ("icon_256x256@2x.png", 512),
    ("icon_512x512.png", 512),
    ("icon_512x512@2x.png", 1024)
]

func color(_ hex: UInt32, alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xFF) / 255,
        green: CGFloat((hex >> 8) & 0xFF) / 255,
        blue: CGFloat(hex & 0xFF) / 255,
        alpha: alpha
    )
}

func roundedRect(_ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat, _ r: CGFloat) -> NSBezierPath {
    NSBezierPath(roundedRect: NSRect(x: x, y: y, width: w, height: h), xRadius: r, yRadius: r)
}

func roundedPolygon(_ points: [NSPoint], radius: CGFloat) -> NSBezierPath {
    let path = CGMutablePath()
    guard points.count > 2 else { return NSBezierPath() }
    let start = NSPoint(
        x: (points[points.count - 1].x + points[0].x) / 2,
        y: (points[points.count - 1].y + points[0].y) / 2
    )
    path.move(to: start)
    for index in 0..<points.count {
        path.addArc(
            tangent1End: points[index],
            tangent2End: points[(index + 1) % points.count],
            radius: radius
        )
    }
    path.closeSubpath()
    return NSBezierPath(cgPath: path)
}

func drawIcon() {
    // Squircle background with a soft vertical gradient.
    let background = roundedRect(100, 100, 824, 824, 185)
    let gradient = NSGradient(colors: [color(0x1D4A7A), color(0x0B5E7D)])
    gradient?.draw(in: background, angle: -90)

    // A faint top highlight keeps the tile from looking flat.
    color(0xFFFFFF, alpha: 0.10).setStroke()
    background.lineWidth = 3
    background.stroke()

    // The drive follows the menu-bar symbol: a trapezoid body, a separate
    // tray with a status light, and a line below the tray that ends in a node.
    let body = roundedPolygon(
        [
            NSPoint(x: 340, y: 795),
            NSPoint(x: 684, y: 795),
            NSPoint(x: 740, y: 600),
            NSPoint(x: 284, y: 600)
        ],
        radius: 70
    )
    let tray = roundedRect(276, 468, 472, 118, 59)

    let shadow = NSShadow()
    shadow.shadowColor = color(0x000000, alpha: 0.30)
    shadow.shadowBlurRadius = 26
    shadow.shadowOffset = NSSize(width: 0, height: -10)
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    NSGradient(colors: [color(0xFFFFFF), color(0xE4EEF5)])?.draw(in: body, angle: -90)
    NSGradient(colors: [color(0xFFFFFF), color(0xEDF4F8)])?.draw(in: tray, angle: -90)
    NSGraphicsContext.restoreGraphicsState()

    color(0x2BA9C4).setFill()
    NSBezierPath(ovalIn: NSRect(x: 653, y: 504, width: 46, height: 46)).fill()

    let linkColor = color(0x63D8EA)
    linkColor.setFill()
    linkColor.setStroke()

    // Stem from the tray to the node.
    let stem = NSBezierPath()
    stem.move(to: NSPoint(x: 512, y: 468))
    stem.line(to: NSPoint(x: 512, y: 350))
    stem.lineWidth = 28
    stem.lineCapStyle = .round
    stem.stroke()

    // The node sits on the line below, as in the symbol.
    let rail = NSBezierPath()
    rail.move(to: NSPoint(x: 270, y: 300))
    rail.line(to: NSPoint(x: 754, y: 300))
    rail.lineWidth = 28
    rail.lineCapStyle = .round
    rail.stroke()

    NSBezierPath(ovalIn: NSRect(x: 458, y: 246, width: 108, height: 108)).fill()
}

func render(pixels: Int, to url: URL) throws {
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil,
        pixelsWide: pixels,
        pixelsHigh: pixels,
        bitsPerSample: 8,
        samplesPerPixel: 4,
        hasAlpha: true,
        isPlanar: false,
        colorSpaceName: .deviceRGB,
        bytesPerRow: 0,
        bitsPerPixel: 0
    ) else {
        fatalError("cannot allocate a \(pixels)px bitmap")
    }
    bitmap.size = NSSize(width: designSize, height: designSize)

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    NSGraphicsContext.current?.imageInterpolation = .high
    // The rep's logical size is the 1024-point design, so the context already
    // maps that space onto the pixel grid; scaling here again would shrink the
    // artwork into the bottom-left corner of every smaller representation.
    drawIcon()
    NSGraphicsContext.restoreGraphicsState()

    guard let png = bitmap.representation(using: .png, properties: [:]) else {
        fatalError("cannot encode \(url.lastPathComponent)")
    }
    try png.write(to: url)
}

try? FileManager.default.removeItem(at: iconset)
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
for (name, pixels) in variants {
    try render(pixels: pixels, to: iconset.appendingPathComponent(name))
}

let iconutil = Process()
iconutil.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
iconutil.arguments = ["-c", "icns", iconset.path, "-o", output.path]
try iconutil.run()
iconutil.waitUntilExit()
guard iconutil.terminationStatus == 0 else {
    FileHandle.standardError.write(Data("iconutil failed\n".utf8))
    exit(1)
}
try? FileManager.default.removeItem(at: iconset)
print("wrote \(output.path)")
