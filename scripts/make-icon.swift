// Draws the Cirrus app icon (1024×1024 PNG): the black geometric cloud mark on white. No shadows.
// Usage: swift scripts/make-icon.swift out.png
import AppKit

let out = CommandLine.arguments.dropFirst().first ?? "icon.png"
let size: CGFloat = 1024
let image = NSImage(size: NSSize(width: size, height: size))
image.lockFocus()

// macOS draws icons inside a squircle; keep the body white and the mark black.
let body = NSRect(x: 100, y: 100, width: 824, height: 824)
NSColor.white.setFill()
NSBezierPath(roundedRect: body, xRadius: 186, yRadius: 186).fill()

// Mark geometry on a 24×16 grid (bar + two half discs), centred, AppKit coordinates (y up).
let s: CGFloat = 20
let w = 24 * s, h = 16 * s
let ox = (size - w) / 2, oy = (size - h) / 2 - 20
NSColor.black.setFill()
NSBezierPath(rect: NSRect(x: ox, y: oy, width: w, height: 6 * s)).fill()
func halfDisc(cx: CGFloat, radius: CGFloat) {
    let p = NSBezierPath()
    let center = NSPoint(x: ox + cx * s, y: oy + 6 * s)
    p.move(to: NSPoint(x: center.x - radius * s, y: center.y))
    p.appendArc(withCenter: center, radius: radius * s, startAngle: 180, endAngle: 0, clockwise: true)
    p.close()
    p.fill()
}
halfDisc(cx: 6, radius: 6)
halfDisc(cx: 15, radius: 9)

image.unlockFocus()
let rep = NSBitmapImageRep(data: image.tiffRepresentation!)!
try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: out))
