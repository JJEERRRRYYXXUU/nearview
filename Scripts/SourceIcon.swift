// Render Nearview's display pair for the private feed without shipping a local resource.
import AppKit

let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 512, pixelsHigh: 512, bitsPerSample: 8,
                              samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                              bytesPerRow: 0, bitsPerPixel: 0)!
let context = NSGraphicsContext(bitmapImageRep: bitmap)!
NSGraphicsContext.saveGraphicsState()
NSGraphicsContext.current = context
let background = NSGradient(starting: NSColor(srgbRed: 0, green: 0.33, blue: 0.83, alpha: 1),
                            ending: NSColor(srgbRed: 0.15, green: 0.68, blue: 1, alpha: 1))!
let canvas = NSRect(x: 0, y: 0, width: 512, height: 512)
background.draw(in: canvas, angle: 90)
NSColor.white.set()
func display(_ bounds: NSRect) {
    let outline = NSBezierPath(roundedRect: bounds, xRadius: 18, yRadius: 18)
    outline.lineWidth = 20
    outline.stroke()
    let foot = NSRect(x: bounds.midX - 48, y: bounds.minY - 44, width: 96, height: 18)
    NSBezierPath(roundedRect: foot, xRadius: 9, yRadius: 9).fill()
    NSBezierPath(rect: NSRect(x: bounds.midX - 15, y: foot.midY, width: 30, height: 34)).fill()
}
display(NSRect(x: 77, y: 197, width: 267, height: 181))
NSGraphicsContext.saveGraphicsState()
NSBezierPath(roundedRect: NSRect(x: 210, y: 77, width: 258, height: 231), xRadius: 33, yRadius: 33).addClip()
background.draw(in: canvas, angle: 90)
NSGraphicsContext.restoreGraphicsState()
NSColor.white.set()
display(NSRect(x: 236, y: 141, width: 201, height: 139))
NSGraphicsContext.restoreGraphicsState()
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
