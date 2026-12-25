import AppKit
import CoreGraphics

let path = CommandLine.arguments[1]
let size = 1024
let colorSpace = CGColorSpaceCreateDeviceRGB()
guard let ctx = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                          bytesPerRow: size * 4, space: colorSpace,
                          bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else {
    fatalError("Unable to create icon canvas")
}
func color(_ r: CGFloat, _ g: CGFloat, _ b: CGFloat) -> CGColor {
    CGColor(red: r, green: g, blue: b, alpha: 1)
}
func fill(_ rect: CGRect, radius: CGFloat, color: CGColor) {
    ctx.setFillColor(color)
    ctx.addPath(CGPath(roundedRect: rect, cornerWidth: radius, cornerHeight: radius, transform: nil))
    ctx.fillPath()
}
let ink = color(0.075, 0.10, 0.15)
let paper = color(0.97, 0.98, 0.99)
let mint = color(0.36, 0.83, 0.73)
ctx.setFillColor(ink)
ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
fill(CGRect(x: 152, y: 283, width: 720, height: 458), radius: 72, color: paper)
fill(CGRect(x: 181, y: 312, width: 662, height: 400), radius: 48, color: ink)
let keyW: CGFloat = 68
let gap: CGFloat = 16
for row in 0..<2 {
    for col in 0..<7 {
        let x = CGFloat(226) + CGFloat(col) * (keyW + gap)
        let y = CGFloat(573) - CGFloat(row) * 94
        fill(CGRect(x: x, y: y, width: keyW, height: 66), radius: 12, color: paper)
    }
}
fill(CGRect(x: 226, y: 385, width: 68, height: 66), radius: 12, color: paper)
fill(CGRect(x: 310, y: 385, width: 404, height: 66), radius: 12, color: mint)
fill(CGRect(x: 730, y: 385, width: 68, height: 66), radius: 12, color: paper)
guard let image = ctx.makeImage(),
      let data = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) else {
    fatalError("Unable to encode app icon")
}
try data.write(to: URL(fileURLWithPath: path), options: .atomic)
