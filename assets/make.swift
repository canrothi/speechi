// Draws AppIcon.icns and menubar_icon_dark.png from the two SVGs. Run from the repo root: swift assets/make.swift
import AppKit

func png(_ svg: String, _ pixels: Int, to path: String) throws {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
                               colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
    NSImage(contentsOfFile: svg)!.draw(in: NSRect(x: 0, y: 0, width: pixels, height: pixels))
    NSGraphicsContext.current?.flushGraphics()
    try rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
}

let set = NSTemporaryDirectory() + "Speechi-\(ProcessInfo.processInfo.processIdentifier).iconset"
try FileManager.default.createDirectory(atPath: set, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    try png("assets/app.svg", size, to: "\(set)/icon_\(size)x\(size).png")
    try png("assets/app.svg", 2 * size, to: "\(set)/icon_\(size)x\(size)@2x.png")
}
try png("assets/menubar.svg", 36, to: "assets/menubar_icon_dark.png")  // 18 points on a Retina screen
let tool = try Process.run(URL(fileURLWithPath: "/usr/bin/iconutil"), arguments: ["-c", "icns", "-o", "assets/AppIcon.icns", set])
tool.waitUntilExit()
exit(tool.terminationStatus)
