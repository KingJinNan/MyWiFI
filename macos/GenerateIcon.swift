import CoreGraphics
import Foundation
import ImageIO
import UniformTypeIdentifiers

let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: red, green: green, blue: blue, alpha: alpha)
}

func rounded(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, radius: CGFloat) -> CGPath {
    CGPath(roundedRect: CGRect(x: x, y: y, width: width, height: height),
           cornerWidth: radius, cornerHeight: radius, transform: nil)
}

func renderIcon(size: Int) -> CGImage {
    let context = CGContext(data: nil, width: size, height: size, bitsPerComponent: 8,
                            bytesPerRow: 0, space: colorSpace,
                            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)

    let plate = rounded(100, 100, 824, 824, radius: 184)
    let gradient = CGGradient(colorsSpace: colorSpace,
                              colors: [color(0.13, 0.29, 0.45), color(0.05, 0.10, 0.19)] as CFArray,
                              locations: nil)!
    context.saveGState()
    context.addPath(plate)
    context.clip()
    context.drawLinearGradient(gradient, start: CGPoint(x: 200, y: 900),
                               end: CGPoint(x: 824, y: 124), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()

    context.setStrokeColor(color(0.69, 0.88, 1, 0.27))
    context.setLineWidth(6)
    context.addPath(rounded(104, 104, 816, 816, radius: 180))
    context.strokePath()

    context.setStrokeColor(color(0.88, 0.98, 1))
    context.setLineWidth(49)
    context.setLineCap(.round)
    for radius: CGFloat in [252, 156] {
        context.beginPath()
        context.addArc(center: CGPoint(x: 512, y: 444), radius: radius,
                       startAngle: .pi * 0.245, endAngle: .pi * 0.755, clockwise: false)
        context.strokePath()
    }

    context.setFillColor(color(0.32, 0.86, 0.75))
    context.addPath(rounded(357, 330, 310, 134, radius: 67))
    context.fillPath()
    context.setFillColor(color(0.06, 0.16, 0.26))
    context.fillEllipse(in: CGRect(x: 544, y: 353, width: 88, height: 88))
    return context.makeImage()!
}

let directory = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
for size in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        let file = directory.appendingPathComponent("icon_\(size)x\(size)\(suffix).png")
        guard let destination = CGImageDestinationCreateWithURL(file as CFURL, UTType.png.identifier as CFString, 1, nil) else {
            throw CocoaError(.fileWriteUnknown)
        }
        CGImageDestinationAddImage(destination, renderIcon(size: size * scale), nil)
        guard CGImageDestinationFinalize(destination) else { throw CocoaError(.fileWriteUnknown) }
    }
}
