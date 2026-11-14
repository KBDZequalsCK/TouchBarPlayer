// Generates the 1024 px source image for AppIcon.iconset.
// Usage: swift make_icon.swift /tmp/icon_1024.png

import AppKit

guard CommandLine.arguments.count > 1 else {
    print("usage: swift make_icon.swift <output.png>")
    exit(1)
}

let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()

let rect = NSRect(x: 0, y: 0, width: size, height: size).insetBy(dx: 48, dy: 48)
let path = NSBezierPath(roundedRect: rect, xRadius: 210, yRadius: 210)
NSColor(calibratedRed: 0.09, green: 0.09, blue: 0.11, alpha: 1).setFill()
path.fill()

if let symbol = NSImage(systemSymbolName: "play.rectangle.fill", accessibilityDescription: nil) {
    let config = NSImage.SymbolConfiguration(pointSize: 520, weight: .medium)
    if let configured = symbol.withSymbolConfiguration(config) {
        let symbolSize = configured.size
        let tinted = NSImage(size: symbolSize)
        tinted.lockFocus()
        configured.draw(in: NSRect(origin: .zero, size: symbolSize))
        NSColor.white.setFill()
        NSRect(origin: .zero, size: symbolSize).fill(using: .sourceAtop)
        tinted.unlockFocus()

        let target = NSRect(x: (size - symbolSize.width) / 2,
                            y: (size - symbolSize.height) / 2,
                            width: symbolSize.width,
                            height: symbolSize.height)
        tinted.draw(in: target)
    }
}

image.unlockFocus()

guard let tiff = image.tiffRepresentation,
      let bitmap = NSBitmapImageRep(data: tiff),
      let png = bitmap.representation(using: .png, properties: [:]) else {
    exit(1)
}
try png.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
