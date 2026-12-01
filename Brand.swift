import AppKit

private func verseMark() -> NSBezierPath {
    let path = NSBezierPath()
    path.move(to: NSPoint(x: 28, y: 25))
    path.curve(to: NSPoint(x: 40, y: 65), controlPoint1: NSPoint(x: 33, y: 38), controlPoint2: NSPoint(x: 34, y: 57))
    path.curve(to: NSPoint(x: 56, y: 76), controlPoint1: NSPoint(x: 44, y: 73), controlPoint2: NSPoint(x: 49, y: 77))
    path.curve(to: NSPoint(x: 80, y: 74), controlPoint1: NSPoint(x: 66, y: 74), controlPoint2: NSPoint(x: 74, y: 71))
    path.move(to: NSPoint(x: 23, y: 49))
    path.curve(to: NSPoint(x: 49, y: 51), controlPoint1: NSPoint(x: 31, y: 55), controlPoint2: NSPoint(x: 42, y: 53))
    path.curve(to: NSPoint(x: 65, y: 51), controlPoint1: NSPoint(x: 55, y: 49), controlPoint2: NSPoint(x: 60, y: 48))
    path.lineWidth = 6.5
    path.lineCapStyle = .round
    return path
}

func lyricsMenuIcon() -> NSImage {
    let icon = NSImage(size: NSSize(width: 18, height: 18), flipped: false) { _ in
        NSGraphicsContext.saveGraphicsState()
        let scale = NSAffineTransform()
        scale.translateX(by: -3.8, yBy: -3.2)
        scale.scale(by: 0.25)
        scale.concat()
        let mark = verseMark()
        mark.lineWidth = 6
        NSColor.black.setStroke()
        mark.stroke()
        NSGraphicsContext.restoreGraphicsState()
        return true
    }
    icon.isTemplate = true
    icon.accessibilityDescription = "FreeKey Verse"
    return icon
}

func renderVerseIcon(to url: URL) throws {
    let pixels = 1024
    let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
                                  bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                                  colorSpaceName: .deviceRGB,
                                  bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)
    let scale = NSAffineTransform()
    scale.scale(by: CGFloat(pixels) / 100)
    scale.concat()

    let tile = NSBezierPath(roundedRect: NSRect(x: 9, y: 9, width: 82, height: 82), xRadius: 19, yRadius: 19)
    let background = NSGradient(starting: NSColor(srgbRed: 0.18, green: 0.13, blue: 0.29, alpha: 1),
                                ending: NSColor(srgbRed: 0.045, green: 0.062, blue: 0.10, alpha: 1))!
    background.draw(in: tile, angle: -65)
    tile.lineWidth = 0.25
    NSColor(white: 1, alpha: 0.21).setStroke()
    tile.stroke()

    let mark = verseMark()
    let outline = mark.cgPath.copy(strokingWithWidth: mark.lineWidth, lineCap: .round, lineJoin: .round, miterLimit: 10)
    let ink = NSGradient(starting: NSColor(srgbRed: 0.61, green: 0.92, blue: 0.94, alpha: 1),
                         ending: NSColor(srgbRed: 0.83, green: 0.68, blue: 0.99, alpha: 1))!
    ink.draw(in: NSBezierPath(cgPath: outline), angle: 48)

    let spark = NSBezierPath(ovalIn: NSRect(x: 71, y: 48.5, width: 4, height: 4))
    NSColor(srgbRed: 0.89, green: 0.77, blue: 1, alpha: 1).setFill()
    spark.fill()
    NSGraphicsContext.restoreGraphicsState()
    try bitmap.representation(using: .png, properties: [:])!.write(to: url)
}
