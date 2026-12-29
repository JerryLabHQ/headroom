// Draws the app icon. Run with: swift scripts/make-icon.swift Resources/AppIcon.icns
import AppKit

let output = CommandLine.arguments[1]
let set = NSTemporaryDirectory() + "Headroom-\(getpid()).iconset"
try FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)

func draw(_ pixels: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    let c = NSGraphicsContext.current!.cgContext
    c.scaleBy(x: CGFloat(pixels) / 1024, y: CGFloat(pixels) / 1024)
    func color(_ hex: UInt32, _ a: CGFloat = 1) -> CGColor {
        CGColor(srgbRed: CGFloat(hex >> 16 & 255) / 255, green: CGFloat(hex >> 8 & 255) / 255, blue: CGFloat(hex & 255) / 255, alpha: a)
    }
    let tile = CGPath(roundedRect: CGRect(x: 100, y: 100, width: 824, height: 824), cornerWidth: 186, cornerHeight: 186, transform: nil)
    c.saveGState()
    c.setShadow(offset: CGSize(width: 0, height: -12), blur: 28, color: color(0x000000, 0.3))
    c.addPath(tile); c.setFillColor(color(0x1B4F9C)); c.fillPath()
    c.restoreGState()
    c.saveGState()
    c.addPath(tile); c.clip()
    let sky = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [color(0x4AA3F5), color(0x1D5FBF)] as CFArray, locations: [0, 1])!
    c.drawLinearGradient(sky, start: CGPoint(x: 512, y: 924), end: CGPoint(x: 512, y: 100), options: [])
    c.restoreGState()
    // Three full layers low in the tile, and clear space above them.
    for (y, alpha) in [(238.0, 1.0), (356.0, 0.82), (474.0, 0.62)] {
        c.addPath(CGPath(roundedRect: CGRect(x: 262, y: y, width: 500, height: 86), cornerWidth: 26, cornerHeight: 26, transform: nil))
        c.setFillColor(color(0xFFFFFF, alpha)); c.fillPath()
    }
    // The room that's left.
    c.setStrokeColor(color(0xFFFFFF, 0.55)); c.setLineWidth(18); c.setLineCap(.round); c.setLineDash(phase: 0, lengths: [4, 38])
    c.addPath(CGPath(roundedRect: CGRect(x: 271, y: 608, width: 482, height: 172), cornerWidth: 30, cornerHeight: 30, transform: nil)); c.strokePath()
    NSGraphicsContext.restoreGraphicsState()
    return rep.representation(using: .png, properties: [:])!
}
for size in [16, 32, 128, 256, 512] {
    try draw(size).write(to: URL(fileURLWithPath: "\(set)/icon_\(size)x\(size).png"))
    try draw(size * 2).write(to: URL(fileURLWithPath: "\(set)/icon_\(size)x\(size)@2x.png"))
}
let tool = Process()
tool.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil"); tool.arguments = ["-c", "icns", set, "-o", output]
try tool.run(); tool.waitUntilExit()
try FileManager.default.removeItem(atPath: set)
exit(tool.terminationStatus)
