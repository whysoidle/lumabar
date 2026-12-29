import Cocoa
import ImageIO

// Generates assets/AppIcon.icns (1024px RGBA transparent squircle -> icns via sips)

func drawLumaEmblem(in rect: CGRect, color: NSColor, lineScale: CGFloat) {
    let cx = rect.midX
    let cy = rect.midY
    let r = min(rect.width, rect.height) * 0.5

    let ringR = r * 0.74
    let lw = max(1.0, r * 0.165 * lineScale)

    let arc1 = NSBezierPath()
    arc1.appendArc(withCenter: NSPoint(x: cx, y: cy), radius: ringR, startAngle: 20, endAngle: 160, clockwise: false)
    arc1.lineWidth = lw
    arc1.lineCapStyle = .round
    color.setStroke()
    arc1.stroke()

    let arc2 = NSBezierPath()
    arc2.appendArc(withCenter: NSPoint(x: cx, y: cy), radius: ringR, startAngle: 200, endAngle: 340, clockwise: false)
    arc2.lineWidth = lw
    arc2.lineCapStyle = .round
    arc2.stroke()

    let dotR = lw * 0.52
    for deg in [160.0, 340.0] {
        let rad = CGFloat(deg * .pi / 180.0)
        let dx = cx + cos(rad) * ringR
        let dy = cy + sin(rad) * ringR
        let dot = NSBezierPath(ovalIn: CGRect(x: dx - dotR, y: dy - dotR, width: dotR * 2, height: dotR * 2))
        color.setFill()
        dot.fill()
    }

    let sr = r * 0.44
    let cp = sr * 0.24
    let star = NSBezierPath()
    star.move(to: NSPoint(x: cx, y: cy + sr))
    star.curve(to: NSPoint(x: cx + sr, y: cy), controlPoint1: NSPoint(x: cx + cp * 0.4, y: cy + cp), controlPoint2: NSPoint(x: cx + cp, y: cy + cp * 0.4))
    star.curve(to: NSPoint(x: cx, y: cy - sr), controlPoint1: NSPoint(x: cx + cp, y: cy - cp * 0.4), controlPoint2: NSPoint(x: cx + cp * 0.4, y: cy - cp))
    star.curve(to: NSPoint(x: cx - sr, y: cy), controlPoint1: NSPoint(x: cx - cp * 0.4, y: cy - cp), controlPoint2: NSPoint(x: cx - cp, y: cy - cp * 0.4))
    star.curve(to: NSPoint(x: cx, y: cy + sr), controlPoint1: NSPoint(x: cx - cp, y: cy + cp * 0.4), controlPoint2: NSPoint(x: cx - cp * 0.4, y: cy + cp))
    star.close()
    color.setFill()
    star.fill()
}

func renderAppIconCG(px: Int) -> CGImage {
    let cs = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
    let ctx = CGContext(
        data: nil,
        width: px,
        height: px,
        bitsPerComponent: 8,
        bytesPerRow: px * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    )!
    ctx.clear(CGRect(x: 0, y: 0, width: px, height: px))

    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = NSGraphicsContext(cgContext: ctx, flipped: false)

    let s = CGFloat(px)
    let inset = s * 0.095
    let box = CGRect(x: inset, y: inset, width: s - inset * 2, height: s - inset * 2)
    let corner = box.width * 0.225
    let bgPath = NSBezierPath(roundedRect: box, xRadius: corner, yRadius: corner)

    // Deep twilight indigo -> plum -> warm sunset peach gradient
    let grad = NSGradient(colorsAndLocations:
        (NSColor(calibratedRed: 0.11, green: 0.10, blue: 0.24, alpha: 1.0), 0.0),
        (NSColor(calibratedRed: 0.28, green: 0.16, blue: 0.37, alpha: 1.0), 0.52),
        (NSColor(calibratedRed: 0.91, green: 0.50, blue: 0.46, alpha: 1.0), 1.0)
    )!
    grad.draw(in: bgPath, angle: -42)

    NSColor.white.withAlphaComponent(0.18).setStroke()
    bgPath.lineWidth = max(1.0, s * 0.012)
    bgPath.stroke()

    let glowRect = box.insetBy(dx: box.width * 0.14, dy: box.height * 0.14)
    let glow = NSGradient(starting: NSColor(calibratedRed: 1.0, green: 0.86, blue: 0.78, alpha: 0.28),
                          ending: NSColor(calibratedRed: 1.0, green: 0.86, blue: 0.78, alpha: 0.0))!
    glow.draw(in: NSBezierPath(ovalIn: glowRect), relativeCenterPosition: .zero)

    let emblemRect = box.insetBy(dx: box.width * 0.15, dy: box.height * 0.15)
    drawLumaEmblem(in: emblemRect, color: NSColor.white, lineScale: 0.95)

    NSGraphicsContext.restoreGraphicsState()
    return ctx.makeImage()!
}

func pngBytes(for cg: CGImage) -> Data {
    let data = NSMutableData()
    if let dest = CGImageDestinationCreateWithData(data as CFMutableData, "public.png" as CFString, 1, nil) {
        CGImageDestinationAddImage(dest, cg, nil)
        CGImageDestinationFinalize(dest)
    }
    return data as Data
}

func appendU32BE(_ data: inout Data, _ val: UInt32) {
    var be = val.bigEndian
    withUnsafeBytes(of: &be) { data.append(contentsOf: $0) }
}

let args = CommandLine.arguments
guard args.count >= 2 else { exit(1) }
let outIcns = URL(fileURLWithPath: args[1])

// Standard macOS PNG-backed ICNS chunks (32, 64, 128, 256, 512, 1024 px)
let chunks: [(String, Int)] = [
    ("icp5", 32),
    ("ic11", 32),
    ("ic12", 64),
    ("ic07", 128),
    ("ic13", 256),
    ("ic08", 256),
    ("ic14", 512),
    ("ic09", 512),
    ("ic10", 1024),
]

var body = Data()
for (tag, px) in chunks {
    let png = pngBytes(for: renderAppIconCG(px: px))
    body.append(tag.data(using: .ascii)!)
    appendU32BE(&body, UInt32(8 + png.count))
    body.append(png)
}

var icns = Data()
icns.append("icns".data(using: .ascii)!)
appendU32BE(&icns, UInt32(8 + body.count))
icns.append(body)

try icns.write(to: outIcns)
print("Wrote native macOS ICNS (\(icns.count / 1024) KB) -> \(outIcns.path)")
