// Renders the Leveler app icon: white audio level bars on a blue tile.
//
// Usage: swift Tools/make-icon.swift <output-dir>
// Writes icon_<size>.png for 16…1024 into <output-dir>.
import AppKit

let canvas: CGFloat = 1024
/// Size of the bar group relative to its original drawing; smaller means more padding.
let barScale: CGFloat = 0.82

func color(_ hex: UInt32, _ alpha: CGFloat = 1) -> CGColor {
    CGColor(srgbRed: CGFloat(hex >> 16 & 0xFF) / 255, green: CGFloat(hex >> 8 & 0xFF) / 255, blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
}

/// macOS-style continuous-corner tile (superellipse) inside the standard 824pt icon grid.
func tilePath() -> CGPath {
    let rect = CGRect(x: 100, y: 100, width: 824, height: 824)
    let path = CGMutablePath()
    let n: CGFloat = 5
    let a = rect.width / 2, b = rect.height / 2
    for i in 0...720 {
        let t = CGFloat(i) / 720 * 2 * .pi
        let c = cos(t), s = sin(t)
        let x = rect.midX + a * copysign(pow(abs(c), 2 / n), c)
        let y = rect.midY + b * copysign(pow(abs(s), 2 / n), s)
        i == 0 ? path.move(to: CGPoint(x: x, y: y)) : path.addLine(to: CGPoint(x: x, y: y))
    }
    path.closeSubpath()
    return path
}

func fill(_ path: CGPath, in context: CGContext, gradient colors: [CGColor], locations: [CGFloat], from start: CGPoint, to end: CGPoint) {
    context.saveGState()
    context.addPath(path)
    context.clip(using: .winding)
    let gradient = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colors as CFArray, locations: locations)!
    context.drawLinearGradient(gradient, start: start, end: end, options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    context.restoreGState()
}

/// Five level-meter bars, tallest in the middle, centred on the tile.
func barPaths() -> [CGPath] {
    let heights: [CGFloat] = [0.40, 0.68, 1.0, 0.80, 0.52]
    let barWidth: CGFloat = 92 * barScale
    let gap: CGFloat = 46 * barScale
    let maxHeight: CGFloat = 520 * barScale
    let totalWidth = CGFloat(heights.count) * barWidth + CGFloat(heights.count - 1) * gap
    let left = 512 - totalWidth / 2
    let centerY: CGFloat = 512
    return heights.enumerated().map { i, h in
        let height = maxHeight * h
        let rect = CGRect(x: left + CGFloat(i) * (barWidth + gap), y: centerY - height / 2, width: barWidth, height: height)
        return CGPath(roundedRect: rect, cornerWidth: barWidth / 2, cornerHeight: barWidth / 2, transform: nil)
    }
}

func render(size: Int) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: size, pixelsHigh: size, bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    let context = NSGraphicsContext(bitmapImageRep: rep)!.cgContext
    context.scaleBy(x: CGFloat(size) / canvas, y: CGFloat(size) / canvas)
    context.setShouldAntialias(true)

    let tile = tilePath()

    // Drop shadow under the tile, as on system icons.
    context.saveGState()
    context.setShadow(offset: CGSize(width: 0, height: -10), blur: 24, color: color(0x000000, 0.35))
    context.addPath(tile)
    context.setFillColor(color(0x1E4FD8))
    context.fillPath()
    context.restoreGState()

    // Blue tile, lighter at the top.
    fill(tile, in: context, gradient: [color(0x3F8CFF), color(0x2A66F0), color(0x1B46CC)], locations: [0, 0.55, 1],
         from: CGPoint(x: 512, y: 924), to: CGPoint(x: 512, y: 100))

    // Soft glow behind the bars.
    context.saveGState()
    context.addPath(tile)
    context.clip()
    let glow = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: [color(0x8EC5FF, 0.45), color(0x8EC5FF, 0)] as CFArray, locations: [0, 1])!
    context.drawRadialGradient(glow, startCenter: CGPoint(x: 512, y: 512), startRadius: 0, endCenter: CGPoint(x: 512, y: 512), endRadius: 400, options: [])
    context.restoreGState()

    // Bars: shadow, then a white → pale blue gradient.
    for bar in barPaths() {
        context.saveGState()
        context.setShadow(offset: CGSize(width: 0, height: -8), blur: 20, color: color(0x0A2A80, 0.45))
        context.addPath(bar)
        context.setFillColor(color(0xFFFFFF))
        context.fillPath()
        context.restoreGState()
        fill(bar, in: context, gradient: [color(0xFFFFFF), color(0xE6F0FF)], locations: [0, 1],
             from: CGPoint(x: 512, y: 800), to: CGPoint(x: 512, y: 224))
    }

    // Subtle inner rim on the tile.
    context.saveGState()
    context.addPath(tile)
    context.setStrokeColor(color(0xFFFFFF, 0.14))
    context.setLineWidth(3)
    context.strokePath()
    context.restoreGState()

    return rep.representation(using: .png, properties: [:])!
}

let output = URL(fileURLWithPath: CommandLine.arguments.dropFirst().first ?? ".")
try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
for size in [16, 32, 64, 128, 256, 512, 1024] {
    try render(size: size).write(to: output.appending(path: "icon_\(size).png"))
}
print("Wrote icons to \(output.path)")
