// Export the Mac artwork at Apple's app icon and in-app display sizes.
import AppKit

guard CommandLine.arguments.count == 5, let source = NSImage(contentsOfFile: CommandLine.arguments[1]) else {
    throw CocoaError(.fileReadCorruptFile)
}
for (size, inset, output) in [(1024, 60, CommandLine.arguments[2]), (384, 0, CommandLine.arguments[3]), (256, 0, CommandLine.arguments[4])] {
    let alpha: CGImageAlphaInfo = inset == 0 ? .premultipliedLast : .noneSkipLast
    guard let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                                  bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: alpha.rawValue)
    else { throw CocoaError(.fileWriteUnknown) }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: false)
    context.interpolationQuality = .high
    let rect = NSRect(x: 0, y: 0, width: size, height: size)
    if inset > 0 {
        context.setFillColor(red: 0.92, green: 0.95, blue: 1, alpha: 1)
        context.fill(rect)
    }
    source.draw(in: rect.insetBy(dx: CGFloat(inset), dy: CGFloat(inset)))
    NSGraphicsContext.restoreGraphicsState()
    guard let image = context.makeImage(),
          let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])
    else { throw CocoaError(.fileWriteUnknown) }
    try data.write(to: URL(fileURLWithPath: output))
}
