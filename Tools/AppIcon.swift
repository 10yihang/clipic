import AppKit
import ImageIO
import UniformTypeIdentifiers

let destination = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
func color(_ red: CGFloat, _ green: CGFloat, _ blue: CGFloat) -> CGColor {
    CGColor(srgbRed: red, green: green, blue: blue, alpha: 1)
}
func rounded(_ x: CGFloat, _ y: CGFloat, _ width: CGFloat, _ height: CGFloat, _ radius: CGFloat) -> CGPath {
    CGPath(
        roundedRect: CGRect(x: x, y: y, width: width, height: height), cornerWidth: radius, cornerHeight: radius,
        transform: nil)
}
func drawIcon(size: Int) -> CGImage {
    let context = CGContext(
        data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
        space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    let scale = CGFloat(size) / 1024
    context.scaleBy(x: scale, y: scale)
    func paint(_ path: CGPath, from top: CGColor, to bottom: CGColor, y: ClosedRange<CGFloat>) {
        let gradient = CGGradient(colorsSpace: colorSpace, colors: [bottom, top] as CFArray, locations: [0, 1])!
        context.saveGState()
        context.addPath(path)
        context.clip()
        context.drawLinearGradient(
            gradient, start: CGPoint(x: 0, y: y.lowerBound),
            end: CGPoint(x: 0, y: y.upperBound), options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
        context.restoreGState()
    }
    func edge(_ path: CGPath, _ ink: CGColor, width: CGFloat) {
        context.setStrokeColor(ink)
        context.setLineWidth(width)
        context.addPath(path)
        context.strokePath()
    }

    let tile = rounded(96, 96, 832, 832, 184)
    paint(tile, from: color(0.98, 0.99, 1), to: color(0.81, 0.86, 0.96), y: 96...928)
    edge(tile, color(0.70, 0.75, 0.87), width: 5)

    let rear = rounded(355, 386, 396, 354, 83)
    paint(rear, from: color(0.71, 0.74, 0.99), to: color(0.49, 0.56, 0.93), y: 386...740)
    edge(rear, CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 0.55), width: 5)

    let front = CGMutablePath()
    front.move(to: CGPoint(x: 360, y: 634))
    front.addLine(to: CGPoint(x: 608, y: 634))
    front.addQuadCurve(to: CGPoint(x: 681, y: 561), control: CGPoint(x: 681, y: 634))
    front.addLine(to: CGPoint(x: 681, y: 400))
    front.addQuadCurve(to: CGPoint(x: 663, y: 355), control: CGPoint(x: 681, y: 374))
    front.addLine(to: CGPoint(x: 592, y: 283))
    front.addQuadCurve(to: CGPoint(x: 544, y: 264), control: CGPoint(x: 571, y: 264))
    front.addLine(to: CGPoint(x: 360, y: 264))
    front.addQuadCurve(to: CGPoint(x: 278, y: 346), control: CGPoint(x: 278, y: 264))
    front.addLine(to: CGPoint(x: 278, y: 552))
    front.addQuadCurve(to: CGPoint(x: 360, y: 634), control: CGPoint(x: 278, y: 634))
    front.closeSubpath()
    paint(front, from: color(0.33, 0.46, 0.92), to: color(0.24, 0.30, 0.74), y: 264...634)
    edge(front, color(0.28, 0.34, 0.78), width: 4)

    let lift = CGMutablePath()
    lift.move(to: CGPoint(x: 544, y: 264))
    lift.addQuadCurve(to: CGPoint(x: 566, y: 297), control: CGPoint(x: 566, y: 272))
    lift.addLine(to: CGPoint(x: 566, y: 348))
    lift.addQuadCurve(to: CGPoint(x: 603, y: 385), control: CGPoint(x: 566, y: 385))
    lift.addLine(to: CGPoint(x: 651, y: 385))
    lift.addQuadCurve(to: CGPoint(x: 681, y: 400), control: CGPoint(x: 675, y: 385))
    lift.addQuadCurve(to: CGPoint(x: 663, y: 355), control: CGPoint(x: 681, y: 374))
    lift.addLine(to: CGPoint(x: 592, y: 283))
    lift.addQuadCurve(to: CGPoint(x: 544, y: 264), control: CGPoint(x: 571, y: 264))
    lift.closeSubpath()
    paint(lift, from: color(0.79, 0.84, 1), to: color(0.47, 0.59, 0.98), y: 264...400)
    return context.makeImage()!
}
for side in [16, 32, 128, 256, 512] {
    for scale in [1, 2] {
        let suffix = scale == 2 ? "@2x" : ""
        let url = destination.appendingPathComponent("icon_\(side)x\(side)\(suffix).png")
        let encoder = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(encoder, drawIcon(size: side * scale), nil)
        precondition(CGImageDestinationFinalize(encoder))
    }
}
