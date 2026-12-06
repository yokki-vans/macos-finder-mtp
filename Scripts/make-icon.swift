import AppKit

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> NSColor {
    NSColor(srgbRed: red, green: green, blue: blue, alpha: 1)
}

func render(size: Int) throws -> Data {
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
        bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: bitmap)!
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    let scale = CGFloat(size) / 1024
    let transform = NSAffineTransform()
    transform.scale(by: scale)
    transform.concat()

    let tile = NSBezierPath(roundedRect: NSRect(x: 100, y: 100, width: 824, height: 824), xRadius: 190, yRadius: 190)
    let shadow = NSShadow()
    shadow.shadowOffset = NSSize(width: 0, height: -14)
    shadow.shadowBlurRadius = 28
    shadow.shadowColor = NSColor.black.withAlphaComponent(0.25)
    NSGraphicsContext.saveGraphicsState()
    shadow.set()
    color(0.04, 0.17, 0.22).setFill()
    tile.fill()
    NSGraphicsContext.restoreGraphicsState()
    NSGradient(starting: color(0.10, 0.38, 0.40), ending: color(0.04, 0.16, 0.24))!.draw(in: tile, angle: -65)

    let cable = NSBezierPath()
    cable.move(to: NSPoint(x: 512, y: 425))
    cable.line(to: NSPoint(x: 512, y: 343))
    cable.curve(to: NSPoint(x: 606, y: 249), controlPoint1: NSPoint(x: 512, y: 291), controlPoint2: NSPoint(x: 554, y: 249))
    cable.line(to: NSPoint(x: 704, y: 249))
    cable.lineWidth = 52
    cable.lineCapStyle = .round
    color(0.46, 0.87, 0.75).setStroke()
    cable.stroke()

    color(0.68, 0.94, 0.85).setFill()
    NSBezierPath(roundedRect: NSRect(x: 424, y: 627, width: 176, height: 148), xRadius: 28, yRadius: 28).fill()
    color(0.90, 1, 0.97).setFill()
    NSBezierPath(roundedRect: NSRect(x: 348, y: 404, width: 328, height: 262), xRadius: 64, yRadius: 64).fill()
    color(0.10, 0.39, 0.39).setFill()
    for x in [463, 531] {
        NSBezierPath(roundedRect: NSRect(x: x, y: 696, width: 30, height: 39), xRadius: 7, yRadius: 7).fill()
    }
    NSBezierPath(roundedRect: NSRect(x: 437, y: 524, width: 150, height: 29), xRadius: 14, yRadius: 14).fill()
    return bitmap.representation(using: .png, properties: [:])!
}

let destination = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        try render(size: size * scale).write(to: destination.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
    }
}
