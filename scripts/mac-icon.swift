// Take the iOS asset as the only artwork. The Finder/Dock ICNS supplies
// its own rounded mask because AppKit doesn't apply the iOS icon mask.
import AppKit

let args = CommandLine.arguments
guard args.count == 3, let source = NSImage(contentsOfFile: args[1]) else { exit(1) }
let output = URL(fileURLWithPath: args[2], isDirectory: true)
for side in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let px = side * scale
        let side = CGFloat(side)
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: px, pixelsHigh: px,
            bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
            colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
        bitmap.size = NSSize(width: side, height: side)
        let context = NSGraphicsContext(bitmapImageRep: bitmap)!
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = context
        context.imageInterpolation = .high
        let box = NSRect(x: 0, y: 0, width: side, height: side).insetBy(dx: side * 0.095, dy: side * 0.095)
        let clip = NSBezierPath(roundedRect: box, xRadius: box.width * 0.225, yRadius: box.height * 0.225)
        NSGraphicsContext.saveGraphicsState()
        let shadow = NSShadow()
        shadow.shadowColor = NSColor.black.withAlphaComponent(0.24)
        shadow.shadowBlurRadius = side * 0.032
        shadow.shadowOffset = NSSize(width: 0, height: -side * 0.015)
        shadow.set()
        NSColor.white.setFill()
        clip.fill()
        NSGraphicsContext.restoreGraphicsState()
        clip.addClip()
        source.draw(in: box)
        NSGraphicsContext.restoreGraphicsState()
        let path = "icon_\(Int(side))x\(Int(side))" + (scale == 2 ? "@2x" : "") + ".png"
        try bitmap.representation(using: .png, properties: [:])!.write(to: output.appendingPathComponent(path))
    }
}
