// Draws the app icon: swift scripts/make-icon.swift out.png
import AppKit

let size = 1024
let bitmap = NSBitmapImageRep(
    bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4,
    hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
)!
NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: bitmap)

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> NSColor {
    NSColor(
        srgbRed: CGFloat((hex >> 16) & 0xff) / 255, green: CGFloat((hex >> 8) & 0xff) / 255,
        blue: CGFloat(hex & 0xff) / 255, alpha: alpha
    )
}

// The note: a rounded square inside the usual icon margins.
let note = NSRect(x: 100, y: 100, width: 824, height: 824)
let shape = NSBezierPath(roundedRect: note, xRadius: 150, yRadius: 150)

NSGraphicsContext.saveGraphicsState()
let shadow = NSShadow()
shadow.shadowColor = NSColor.black.withAlphaComponent(0.28)
shadow.shadowOffset = NSSize(width: 0, height: -14)
shadow.shadowBlurRadius = 30
shadow.set()
color(0xFEF39C).setFill()
shape.fill()
NSGraphicsContext.restoreGraphicsState()

NSGraphicsContext.saveGraphicsState()
shape.addClip()
NSGradient(starting: color(0xFFF7AE), ending: color(0xFCE86C))!.draw(in: note, angle: -90)
// The glue band along the top.
color(0xF6DA4E).setFill()
NSRect(x: note.minX, y: note.maxY - 170, width: note.width, height: 170).fill()
// Three written lines.
color(0x2C2712, 0.62).setFill()
for (offset, width) in [(310.0, 520.0), (430.0, 430.0), (550.0, 280.0)] {
    NSBezierPath(
        roundedRect: NSRect(x: note.minX + 110, y: note.maxY - offset - 44, width: width, height: 44),
        xRadius: 22, yRadius: 22
    ).fill()
}
NSGraphicsContext.restoreGraphicsState()

color(0x2C2712, 0.14).setStroke()
shape.lineWidth = 4
shape.stroke()

let output = URL(fileURLWithPath: CommandLine.arguments[1])
try bitmap.representation(using: .png, properties: [:])!.write(to: output)
