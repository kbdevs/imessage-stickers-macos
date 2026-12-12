import AppKit

let root = URL(fileURLWithPath: CommandLine.arguments[1])
let image = NSImage(size: NSSize(width: 1280, height: 640))
image.lockFocus()
NSColor(calibratedRed: 0.059, green: 0.059, blue: 0.055, alpha: 1).setFill()
NSRect(x: 0, y: 0, width: 1280, height: 640).fill()
NSGraphicsContext.current?.imageInterpolation = .high
let white = NSColor(calibratedWhite: 0.95, alpha: 1)
let muted = NSColor(calibratedRed: 0.604, green: 0.600, blue: 0.580, alpha: 1)
let green = NSColor(calibratedRed: 0.204, green: 0.780, blue: 0.349, alpha: 1)
func text(_ value: String, _ x: CGFloat, _ y: CGFloat, _ size: CGFloat, _ color: NSColor, _ weight: NSFont.Weight = .regular) {
    value.draw(at: NSPoint(x: x, y: y), withAttributes: [.font: NSFont.systemFont(ofSize: size, weight: weight), .foregroundColor: color])
}
if let icon = NSImage(contentsOfFile: root.appendingPathComponent("docs/assets/icon.png").path) {
    icon.draw(in: NSRect(x: 72, y: 486, width: 88, height: 88))
}
text("STICKER IMPORT", 185, 530, 24, white, .bold)
text("Make your messages yours.", 72, 382, 52, white, .bold)
text("Full images. Transparent text. Personal Stickers.", 76, 323, 24, muted)
text("NATIVE SWIFTUI", 76, 186, 17, green, .semibold)
text("AUTOMATIC BACKUPS", 76, 146, 17, muted, .medium)
text("BUILD FROM SOURCE", 76, 106, 17, muted, .medium)
if let screenshot = NSImage(contentsOfFile: root.appendingPathComponent("docs/assets/create.png").path) {
    let rect = NSRect(x: 805, y: 156, width: 405, height: 301)
    let card = NSBezierPath(roundedRect: rect.insetBy(dx: -12, dy: -12), xRadius: 18, yRadius: 18)
    NSColor(calibratedWhite: 0.09, alpha: 1).setFill(); card.fill()
    screenshot.draw(in: rect)
}
text("kbdevs / imessage-stickers-macos", 805, 78, 18, muted, .medium)
image.unlockFocus()
try image.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }?.write(to: root.appendingPathComponent("docs/assets/social.png"))
