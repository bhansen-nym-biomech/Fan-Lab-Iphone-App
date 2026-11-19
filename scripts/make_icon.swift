import AppKit
let size = NSSize(width: 1024, height: 1024)
let image = NSImage(size: size)
image.lockFocus()
NSColor(srgbRed: 0.035, green: 0.055, blue: 0.075, alpha: 1).setFill()
NSBezierPath(rect: NSRect(origin: .zero, size: size)).fill()
let mint = NSColor(srgbRed: 0.32, green: 0.94, blue: 0.78, alpha: 1)
mint.setStroke()
let arc = NSBezierPath()
arc.appendArc(withCenter: NSPoint(x: 512, y: 555), radius: 325, startAngle: 25, endAngle: 160, clockwise: false)
arc.lineWidth = 26; arc.lineCapStyle = .round; arc.stroke()
let attributes: [NSAttributedString.Key: Any] = [.font: NSFont.systemFont(ofSize: 230, weight: .black), .foregroundColor: NSColor.white]
("FAN" as NSString).draw(at: NSPoint(x: 235, y: 432), withAttributes: attributes)
("LAB" as NSString).draw(at: NSPoint(x: 245, y: 220), withAttributes: [.font: NSFont.systemFont(ofSize: 210, weight: .black), .foregroundColor: mint])
mint.setFill(); NSBezierPath(ovalIn: NSRect(x: 765, y: 656, width: 65, height: 65)).fill()
image.unlockFocus()
let bitmap = NSBitmapImageRep(data: image.tiffRepresentation!)!
try bitmap.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: CommandLine.arguments[1]))
