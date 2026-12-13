// Regenerate the checked-in icon without launching UI or installing an application.
import AppKit

let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
let source = root.appendingPathComponent("Resources/AppIcon.svg")
let destination = root.appendingPathComponent("Resources/AppIcon.icns")
let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("galley-icon-\(UUID())")
let iconset = temporary.appendingPathComponent("AppIcon.iconset")
try FileManager.default.createDirectory(at: iconset, withIntermediateDirectories: true)
defer { try? FileManager.default.removeItem(at: temporary) }

enum IconError: Error {
  case unreadableSVG(URL)
  case rasterizationFailed(Int)
  case conversionFailed(Int32)
}

guard let image = NSImage(contentsOf: source) else { throw IconError.unreadableSVG(source) }
for size in [16, 32, 128, 256, 512] {
  for scale in [1, 2] {
    let pixels = size * scale
    guard
      let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: pixels, pixelsHigh: pixels,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0),
      let context = NSGraphicsContext(bitmapImageRep: bitmap)
    else { throw IconError.rasterizationFailed(pixels) }
    NSGraphicsContext.saveGraphicsState()
    defer { NSGraphicsContext.restoreGraphicsState() }
    NSGraphicsContext.current = context
    context.imageInterpolation = .high
    let rect = NSRect(x: 0, y: 0, width: pixels, height: pixels)
    context.cgContext.clear(rect)
    image.draw(in: rect)
    guard let png = bitmap.representation(using: .png, properties: [:]) else {
      throw IconError.rasterizationFailed(pixels)
    }
    let suffix = scale == 2 ? "@2x" : ""
    try png.write(to: iconset.appendingPathComponent("icon_\(size)x\(size)\(suffix).png"))
  }
}

let generated = temporary.appendingPathComponent("AppIcon.icns")
let process = Process()
process.executableURL = URL(fileURLWithPath: "/usr/bin/iconutil")
process.arguments = ["-c", "icns", iconset.path, "-o", generated.path]
try process.run()
process.waitUntilExit()
guard process.terminationStatus == 0 else {
  throw IconError.conversionFailed(process.terminationStatus)
}
try Data(contentsOf: generated).write(to: destination, options: .atomic)
print("Generated \(destination.path)")
