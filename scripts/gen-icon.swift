#!/usr/bin/env swift
//
// Den — tvOS app icon / top-shelf art generator.
//
// Renders the "den" mark (handoff option 7e, "spill under the n"): a lowercase
// wordmark whose final `n` is drawn as an arch — the mouth of the den — with warm
// light inside it pooling on the plate below. Every dimension is a fraction of the
// design plate width W, so the mark reproduces proportionally at any asset size.
//
// The app icon is emitted as a three-layer stack so tvOS gives it focus parallax:
//   front  — the `de` glyphs + the arch stroke
//   middle — the light inside the arch's counter
//   back   — the plate + the light pooling on its floor
// Layers are square-cornered on purpose: tvOS applies its own mask. The plate
// radius (0.085 W) only applies off-tvOS (marketing, web, favicon).
//
// Usage: swift scripts/gen-icon.swift [brandassets-root] [marketing-dir]
//
import AppKit
import CoreGraphics
import CoreText
import Foundation

// MARK: - Tokens

let plateColor = CGColor(srgbRed: 0x17 / 255, green: 0x19 / 255, blue: 0x1B / 255, alpha: 1)
let inkColor = CGColor(srgbRed: 0xF2 / 255, green: 0xEF / 255, blue: 0xE9 / 255, alpha: 1)

/// Light inside the arch: brightest at the baseline, falling off to nearly nothing at the shoulder.
func counterLight(_ alpha: CGFloat) -> CGColor {
    CGColor(srgbRed: 255 / 255, green: 250 / 255, blue: 240 / 255, alpha: alpha)
}

/// Light pooling on the plate floor.
func poolLight(_ alpha: CGFloat) -> CGColor {
    CGColor(srgbRed: 255 / 255, green: 247 / 255, blue: 232 / 255, alpha: alpha)
}

let typeFace = "HelveticaNeue-Medium"

// MARK: - Geometry

/// One rendering of the mark: a canvas plus the design plate width the geometry derives from.
///
/// `plateWidth` is the *design* width, which is the canvas width for the icon stack but narrower
/// than the canvas for the top-shelf plates (whose aspect is wider than the mark's). Keeping the
/// two separate lets the wide top shelf show the same mark as the standard one, just more plate.
struct Spec {
    var canvas: CGSize
    var plateWidth: CGFloat
    /// Wordmark size as a fraction of the plate width: 0.24 for the icon, 0.19 for the full-bleed lockup.
    var typeFraction: CGFloat
    /// How far the floor pool's bottom edge sits above the plate bottom, as a fraction of plate width.
    var poolBottomFraction: CGFloat
    /// Plate corner radius as a fraction of plate width. Left nil for tvOS, which masks the icon itself.
    var cornerFraction: CGFloat?

    init(canvas: CGSize, plateWidth: CGFloat? = nil, typeFraction: CGFloat,
         poolBottomFraction: CGFloat, cornerFraction: CGFloat? = nil) {
        self.canvas = canvas
        self.plateWidth = plateWidth ?? canvas.width
        self.typeFraction = typeFraction
        self.poolBottomFraction = poolBottomFraction
        self.cornerFraction = cornerFraction
    }

    /// The icon plate: 5:3, mark at 0.24 W, pool 0.13 W above the bottom.
    static func icon(_ width: CGFloat) -> Spec {
        Spec(canvas: CGSize(width: width, height: width * 0.6), typeFraction: 0.24, poolBottomFraction: 0.13)
    }

    /// The icon plate everywhere tvOS *isn't* — marketing, web, favicon — where nothing masks the
    /// plate, so it carries the mark's own 0.085 W radius.
    static func marketing(_ width: CGFloat) -> Spec {
        Spec(canvas: CGSize(width: width, height: width * 0.6), typeFraction: 0.24,
             poolBottomFraction: 0.13, cornerFraction: 0.085)
    }

    /// The full-bleed lockup used for top shelf and splash: 5:2, smaller type, pool dropped to the floor.
    /// The design width follows the canvas *height* (the lockup plate is 0.4 W tall), so a wider canvas
    /// simply extends the plate around an unchanged mark.
    static func lockup(_ canvas: CGSize) -> Spec {
        Spec(canvas: canvas, plateWidth: canvas.height / 0.4, typeFraction: 0.19, poolBottomFraction: 0.03)
    }
}

/// The arch standing in for the n, as fractions of the lockup width — shared by the wordmark and the favicon.
enum Arch {
    static let width: CGFloat = 0.12
    static let height: CGFloat = 0.1275  // == the e's x-height incl. overshoot, so the arch sits level
    static let stroke: CGFloat = 0.025   // == the d's stem width
    static let radius: CGFloat = 0.06    // fully round shoulder
}

/// Every measurement of one rendering, resolved to points.
struct Metrics {
    var canvas: CGSize
    var font: CTFont
    var glyphs: [CGGlyph]
    /// Pen positions for the `de` glyphs, and the pen advance the arch follows.
    var glyphX: [CGFloat]
    var baselineY: CGFloat      // from the canvas top
    var arch: CGRect            // top-left origin
    var archStroke: CGFloat
    var archRadius: CGFloat
    var pool: CGRect            // top-left origin
}

func metrics(for spec: Spec) -> Metrics {
    let plate = spec.plateWidth
    let fontSize = spec.typeFraction * plate

    // The lockup's own parts (arch, stroke, optical nudge) scale with the type, not with the plate:
    // the full-bleed variant sets smaller type and shrinks the arch to match. `lockupWidth` is the
    // plate width the reference geometry was drawn at for this type size.
    let lockupWidth = fontSize / 0.24

    let tracking = -0.045 * fontSize        // letter-spacing: -0.045em
    let archWidth = Arch.width * lockupWidth
    let archHeight = Arch.height * lockupWidth
    let archStroke = Arch.stroke * lockupWidth
    let archRadius = Arch.radius * lockupWidth
    let gap = 0.0075 * lockupWidth          // arch's left gap from the e
    let padTop = 0.015 * lockupWidth        // optical nudge: centres the x-height block, not the em box

    let font = CTFontCreateWithName(typeFace as CFString, fontSize, nil)
    let resolved = CTFontCopyPostScriptName(font) as String
    guard resolved == typeFace else {
        // A substituted face would need the arch re-measured against its x-height and stem width.
        FileHandle.standardError.write("error: \(typeFace) unavailable (got \(resolved))\n".data(using: .utf8)!)
        exit(1)
    }

    var chars = Array("de".utf16)
    var glyphs = [CGGlyph](repeating: 0, count: chars.count)
    guard CTFontGetGlyphsForCharacters(font, &chars, &glyphs, chars.count) else {
        FileHandle.standardError.write("error: \(typeFace) has no glyph for d/e\n".data(using: .utf8)!)
        exit(1)
    }
    var advances = [CGSize](repeating: .zero, count: glyphs.count)
    CTFontGetAdvancesForGlyphs(font, .horizontal, &glyphs, &advances, glyphs.count)

    // Tracking is added after *every* character, so the trailing one pulls the arch left too.
    let spanAdvance = advances.reduce(0) { $0 + $1.width + tracking }
    let rowWidth = spanAdvance + gap + archWidth
    let rowLeft = (spec.canvas.width - rowWidth) / 2

    var glyphX: [CGFloat] = []
    var pen = rowLeft
    for advance in advances {
        glyphX.append(pen)
        pen += advance.width + tracking
    }

    // The lockup row is a baseline-aligned line box of line-height 1, centred on the plate. The
    // arch's baseline is its bottom edge, so it stands on the text baseline.
    let lineBox = fontSize
    let ascent = CTFontGetAscent(font)
    let descent = CTFontGetDescent(font)
    let baselineFromLineTop = (lineBox - (ascent + descent)) / 2 + ascent
    let above = max(baselineFromLineTop, archHeight)
    let below = max(lineBox - baselineFromLineTop, 0)
    let rowHeight = padTop + above + below
    let baselineY = (spec.canvas.height - rowHeight) / 2 + padTop + above

    let arch = CGRect(x: rowLeft + spanAdvance + gap, y: baselineY - archHeight,
                      width: archWidth, height: archHeight)

    // The pool stays a fraction of the *plate*, centred under the open arch and straddling the baseline.
    let poolWidth = 0.475 * plate
    let poolHeight = 0.24 * plate
    let poolCenterX = 0.655 * plate + (spec.canvas.width - plate) / 2
    let poolBottom = spec.canvas.height - spec.poolBottomFraction * plate
    let pool = CGRect(x: poolCenterX - poolWidth / 2, y: poolBottom - poolHeight,
                      width: poolWidth, height: poolHeight)

    return Metrics(canvas: spec.canvas, font: font, glyphs: glyphs, glyphX: glyphX,
                   baselineY: baselineY, arch: arch, archStroke: archStroke,
                   archRadius: archRadius, pool: pool)
}

// MARK: - Drawing

/// Rounded on the two `maxY` corners, square at the bottom — the arch's open-footed contour.
func archContour(_ rect: CGRect, radius: CGFloat) -> CGPath {
    let r = min(radius, rect.width / 2, rect.height)
    let path = CGMutablePath()
    path.move(to: CGPoint(x: rect.minX, y: rect.minY))
    path.addLine(to: CGPoint(x: rect.minX, y: rect.maxY - r))
    path.addArc(tangent1End: CGPoint(x: rect.minX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.minX + r, y: rect.maxY), radius: r)
    path.addLine(to: CGPoint(x: rect.maxX - r, y: rect.maxY))
    path.addArc(tangent1End: CGPoint(x: rect.maxX, y: rect.maxY),
                tangent2End: CGPoint(x: rect.maxX, y: rect.maxY - r), radius: r)
    path.addLine(to: CGPoint(x: rect.maxX, y: rect.minY))
    path.closeSubpath()
    return path
}

extension Metrics {
    /// Top-left origin rects into the context's bottom-left origin space.
    func flip(_ rect: CGRect) -> CGRect {
        CGRect(x: rect.minX, y: canvas.height - rect.maxY, width: rect.width, height: rect.height)
    }

    var outerArch: CGPath { archContour(flip(arch), radius: archRadius) }

    /// Inside the stroke on the left, top and right; open at the bottom.
    var innerArch: CGPath {
        let inset = CGRect(x: arch.minX + archStroke, y: arch.minY + archStroke,
                           width: arch.width - 2 * archStroke, height: arch.height - archStroke)
        return archContour(flip(inset), radius: archRadius - archStroke)
    }
}

/// Plate fill plus the light pooling on its floor.
func drawBack(_ ctx: CGContext, _ m: Metrics) {
    ctx.setFillColor(plateColor)
    ctx.fill(CGRect(origin: .zero, size: m.canvas))

    let pool = m.flip(m.pool)
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [poolLight(0.34), poolLight(0)] as CFArray,
                              locations: [0, 0.76])!
    ctx.saveGState()
    ctx.translateBy(x: pool.midX, y: pool.midY)
    ctx.scaleBy(x: pool.width / 2, y: pool.height / 2)  // an ellipse, drawn as a unit circle
    ctx.drawRadialGradient(gradient, startCenter: .zero, startRadius: 0,
                           endCenter: .zero, endRadius: 1, options: [])
    ctx.restoreGState()
}

/// The light inside the arch's counter — brightest at the baseline.
func drawMiddle(_ ctx: CGContext, _ m: Metrics) {
    let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                              colors: [counterLight(0.66), counterLight(0.10)] as CFArray,
                              locations: [0, 1])!
    let counter = m.innerArch.boundingBox
    ctx.saveGState()
    ctx.addPath(m.innerArch)
    ctx.clip()
    ctx.drawLinearGradient(gradient,
                           start: CGPoint(x: counter.midX, y: counter.minY),
                           end: CGPoint(x: counter.midX, y: counter.maxY),
                           options: [.drawsBeforeStartLocation, .drawsAfterEndLocation])
    ctx.restoreGState()
}

/// The `de` glyphs and the arch standing in for the n.
func drawFront(_ ctx: CGContext, _ m: Metrics) {
    ctx.setFillColor(inkColor)

    let baseline = m.canvas.height - m.baselineY
    let positions = m.glyphX.map { CGPoint(x: $0, y: baseline) }
    CTFontDrawGlyphs(m.font, m.glyphs, positions, m.glyphs.count, ctx)

    // Stroke as a filled ring so the round shoulder and the open foot stay exact.
    let ring = CGMutablePath()
    ring.addPath(m.outerArch)
    ring.addPath(m.innerArch)
    ctx.addPath(ring)
    ctx.fillPath(using: .evenOdd)
}

// MARK: - Favicon

/// The browser-tab favicon: the arch alone — the n, the den's mouth, with its light — filling its plate and running
/// off the bottom edge. The wordmark's "de" is unreadable at 16 px and only pushed the mark into the middle of a mostly
/// empty square. Larger icons (home screen, PWA) carry the whole wordmark instead; see Output.
///
/// A dark and a light scheme, and an SVG that follows the viewer's colour scheme.
enum Scheme { case dark, light }

/// One scheme's colours as hex, so the SVG and the PNG draw from the same values.
struct Palette {
    var plate: String, ink: String, light: String, lightFrom: CGFloat, lightTo: CGFloat

    static func of(_ scheme: Scheme) -> Palette {
        switch scheme {
        case .dark:
            return Palette(plate: "#17191b", ink: "#f2efe9", light: "#fffaf0", lightFrom: 0.75, lightTo: 0.10)
        // On a light plate the doorway can't be lighter than the wall, so its light turns warm instead.
        case .light:
            return Palette(plate: "#f2efe9", ink: "#17191b", light: "#c98a3a", lightFrom: 0.60, lightTo: 0.08)
        }
    }
}

func cgColor(_ hex: String, _ alpha: CGFloat = 1) -> CGColor {
    let v = Int(hex.dropFirst(), radix: 16)!
    return CGColor(srgbRed: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255,
                   blue: CGFloat(v & 0xFF) / 255, alpha: alpha)
}

struct Favicon {
    let size: CGFloat
    var corner: CGFloat { 0.22 * size }
    var archHeight: CGFloat { 0.9 * size }
    var scale: CGFloat { archHeight / Arch.height }
    var stroke: CGFloat { Arch.stroke * scale }
    var radius: CGFloat { Arch.radius * scale }
    /// Top-left origin, as SVG draws. Standing on the bottom edge, so the arch's open foot runs off the plate.
    var arch: CGRect {
        let width = Arch.width * scale
        return CGRect(x: (size - width) / 2, y: size - archHeight, width: width, height: archHeight)
    }
    var counter: CGRect {
        CGRect(x: arch.minX + stroke, y: arch.minY + stroke, width: arch.width - 2 * stroke, height: arch.height - stroke)
    }

    /// An open-footed arch outline in SVG path syntax (top-left origin).
    static func contour(_ r: CGRect, radius: CGFloat) -> String {
        let n = { (v: CGFloat) in String(format: "%.2f", v) }
        return "M\(n(r.minX)) \(n(r.maxY))V\(n(r.minY + radius))"
            + "A\(n(radius)) \(n(radius)) 0 0 1 \(n(r.maxX)) \(n(r.minY + radius))V\(n(r.maxY))Z"
    }

    /// The arch's ink — the band between `outer` and the counter it encloses — as one outline: up the outer arch,
    /// across the right foot, back over the inner arch, down the left foot. Two contours filled even-odd made the
    /// same shape but closed along one shared baseline, and iOS Safari drew a hairline across the counter's foot
    /// there (seen 2026-10-11 on an iPhone; not in Chrome or macOS WebKit). This outline has no shared edge.
    static func band(_ outer: CGRect, radius: CGFloat, counter inner: CGRect, counterRadius: CGFloat) -> String {
        let n = { (v: CGFloat) in String(format: "%.2f", v) }
        return "M\(n(outer.minX)) \(n(outer.maxY))V\(n(outer.minY + radius))"
            + "A\(n(radius)) \(n(radius)) 0 0 1 \(n(outer.maxX)) \(n(outer.minY + radius))V\(n(outer.maxY))"
            + "H\(n(inner.maxX))V\(n(inner.minY + counterRadius))"
            + "A\(n(counterRadius)) \(n(counterRadius)) 0 0 0 \(n(inner.minX)) \(n(inner.minY + counterRadius))"
            + "V\(n(inner.maxY))Z"
    }

    func css(_ p: Palette) -> String {
        ".plate{fill:\(p.plate)}.ink{fill:\(p.ink)}"
            + ".l0{stop-color:\(p.light);stop-opacity:\(p.lightFrom)}.l1{stop-color:\(p.light);stop-opacity:\(p.lightTo)}"
    }

    /// `scheme` nil: dark by default, light where the viewer's colour scheme is light.
    func svg(_ scheme: Scheme?) -> String {
        let n = { (v: CGFloat) in String(format: "%.2f", v) }
        let style = scheme.map { css(.of($0)) }
            ?? css(.of(.dark)) + "@media (prefers-color-scheme:light){\(css(.of(.light)))}"
        return """
        <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 \(n(size)) \(n(size))">
          <style>\(style)</style>
          <defs>
            <clipPath id="plate"><rect width="\(n(size))" height="\(n(size))" rx="\(n(corner))"/></clipPath>
            <linearGradient id="light" x1="0" y1="1" x2="0" y2="0"><stop offset="0" class="l0"/><stop offset="1" class="l1"/></linearGradient>
          </defs>
          <g clip-path="url(#plate)">
            <rect class="plate" width="\(n(size))" height="\(n(size))"/>
            <path d="\(Favicon.contour(counter, radius: radius - stroke))" fill="url(#light)"/>
            <path class="ink" d="\(Favicon.band(arch, radius: radius, counter: counter, counterRadius: radius - stroke))"/>
          </g>
        </svg>

        """
    }

    func draw(_ ctx: CGContext, _ scheme: Scheme) {
        let p = Palette.of(scheme)
        let flip = { (r: CGRect) in CGRect(x: r.minX, y: size - r.maxY, width: r.width, height: r.height) }
        ctx.addPath(CGPath(roundedRect: CGRect(x: 0, y: 0, width: size, height: size),
                           cornerWidth: corner, cornerHeight: corner, transform: nil))
        ctx.clip()
        ctx.setFillColor(cgColor(p.plate))
        ctx.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let inner = archContour(flip(counter), radius: radius - stroke)
        let light = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                               colors: [cgColor(p.light, p.lightFrom), cgColor(p.light, p.lightTo)] as CFArray,
                               locations: [0, 1])!
        ctx.saveGState()
        ctx.addPath(inner)
        ctx.clip()
        let box = inner.boundingBox
        ctx.drawLinearGradient(light, start: CGPoint(x: box.midX, y: box.minY),
                               end: CGPoint(x: box.midX, y: box.maxY), options: [])
        ctx.restoreGState()
        let ring = CGMutablePath()
        ring.addPath(archContour(flip(arch), radius: radius))
        ring.addPath(inner)
        ctx.addPath(ring)
        ctx.setFillColor(cgColor(p.ink))
        ctx.fillPath(using: .evenOdd)
    }
}

// MARK: - Output

func render(_ spec: Spec, to path: String, layers: [(CGContext, Metrics) -> Void]) {
    let m = metrics(for: spec)
    let width = Int(spec.canvas.width.rounded())
    let height = Int(spec.canvas.height.rounded())
    guard let ctx = CGContext(data: nil, width: width, height: height,
                              bitsPerComponent: 8, bytesPerRow: 0,
                              space: CGColorSpace(name: CGColorSpace.sRGB)!,
                              bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
        FileHandle.standardError.write("error: cannot create a \(width)×\(height) context\n".data(using: .utf8)!)
        exit(1)
    }
    ctx.setAllowsAntialiasing(true)
    ctx.interpolationQuality = .high
    if let fraction = spec.cornerFraction {
        let r = fraction * spec.plateWidth
        ctx.addPath(CGPath(roundedRect: CGRect(origin: .zero, size: spec.canvas),
                           cornerWidth: r, cornerHeight: r, transform: nil))
        ctx.clip()
    }
    for layer in layers { layer(ctx, m) }

    let url = URL(fileURLWithPath: path)
    guard let image = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil) else {
        FileHandle.standardError.write("error: cannot encode \(path)\n".data(using: .utf8)!)
        exit(1)
    }
    CGImageDestinationAddImage(dest, image, nil)
    guard CGImageDestinationFinalize(dest) else {
        FileHandle.standardError.write("error: cannot write \(path)\n".data(using: .utf8)!)
        exit(1)
    }
    print("  \(width)×\(height)  \(url.lastPathComponent)")
}

let args = CommandLine.arguments
let root = args.count > 1 ? args[1] : "App/Den/Assets.xcassets/App Icon & Top Shelf Image.brandassets"
let marketingDir = args.count > 2 ? args[2] : "docs/brand"

let small = "\(root)/App Icon.imagestack"
let large = "\(root)/App Icon - App Store.imagestack"

for (stack, layer, file) in [(small, "Front", "fg_small"), (small, "Middle", "mid_small"), (small, "Back", "bg_small")] {
    let dir = "\(stack)/\(layer).imagestacklayer/Content.imageset"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let draw: (CGContext, Metrics) -> Void = layer == "Front" ? drawFront : (layer == "Middle" ? drawMiddle : drawBack)
    print("App Icon — \(layer)")
    render(.icon(400), to: "\(dir)/\(file)_1x.png", layers: [draw])
    render(.icon(800), to: "\(dir)/\(file)_2x.png", layers: [draw])
}

for (layer, file) in [("Front", "fg_large"), ("Middle", "mid_large"), ("Back", "bg_large")] {
    let dir = "\(large)/\(layer).imagestacklayer/Content.imageset"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    let draw: (CGContext, Metrics) -> Void = layer == "Front" ? drawFront : (layer == "Middle" ? drawMiddle : drawBack)
    print("App Icon - App Store — \(layer)")
    render(.icon(1280), to: "\(dir)/\(file)_1x.png", layers: [draw])
}

// Top shelf is flat (no parallax), so the three layers composite into one image.
let flat: [(CGContext, Metrics) -> Void] = [drawBack, drawMiddle, drawFront]
print("Top Shelf Image")
render(.lockup(CGSize(width: 1920, height: 720)), to: "\(root)/Top Shelf Image.imageset/topshelf_1x.png", layers: flat)
render(.lockup(CGSize(width: 3840, height: 1440)), to: "\(root)/Top Shelf Image.imageset/topshelf_2x.png", layers: flat)
print("Top Shelf Image Wide")
render(.lockup(CGSize(width: 2320, height: 720)), to: "\(root)/Top Shelf Image Wide.imageset/topshelf_wide_1x.png", layers: flat)
render(.lockup(CGSize(width: 4640, height: 1440)), to: "\(root)/Top Shelf Image Wide.imageset/topshelf_wide_2x.png", layers: flat)

// Nothing in the app reads these; they exist for the places tvOS doesn't reach.
try? FileManager.default.createDirectory(atPath: marketingDir, withIntermediateDirectories: true)
print("Marketing (rounded plate, flat)")
render(.marketing(2560), to: "\(marketingDir)/den-icon.png", layers: flat)
render(.lockup(CGSize(width: 2560, height: 1024)), to: "\(marketingDir)/den-lockup.png", layers: flat)

// The web app's icons (den-edge web/public/ carries copies of docs/brand/web/).
let webDir = "\(marketingDir)/web"
try? FileManager.default.createDirectory(atPath: webDir, withIntermediateDirectories: true)

print("Web favicon — the n alone")
let favicon = Favicon(size: 64)
for (scheme, suffix) in [(Scheme?.none, ""), (.dark, "-dark"), (.light, "-light")] {
    let file = "favicon\(suffix).svg"
    do {
        try favicon.svg(scheme).write(toFile: "\(webDir)/\(file)", atomically: true, encoding: .utf8)
        print("  svg  \(file)")
    } catch {
        FileHandle.standardError.write("error: cannot write \(file): \(error)\n".data(using: .utf8)!)
        exit(1)
    }
}
for (scheme, suffix) in [(Scheme.dark, ""), (.light, "-light")] {
    for px in [16, 32, 48] as [CGFloat] {
        render(Spec(canvas: CGSize(width: px, height: px), typeFraction: 0.24, poolBottomFraction: 0),
               to: "\(webDir)/favicon-\(Int(px))\(suffix).png", layers: [{ ctx, _ in
            ctx.scaleBy(x: px / favicon.size, y: px / favicon.size)
            favicon.draw(ctx, scheme)
        }])
    }
}

/// A path in SVG syntax, to two decimals.
func svgPath(_ path: CGPath) -> String {
    let n = { (v: CGFloat) in String(format: "%.2f", v) }
    var d = ""
    path.applyWithBlock { element in
        let p = element.pointee.points
        switch element.pointee.type {
        case .moveToPoint: d += "M\(n(p[0].x)) \(n(p[0].y))"
        case .addLineToPoint: d += "L\(n(p[0].x)) \(n(p[0].y))"
        case .addQuadCurveToPoint: d += "Q\(n(p[0].x)) \(n(p[0].y)) \(n(p[1].x)) \(n(p[1].y))"
        case .addCurveToPoint:
            d += "C\(n(p[0].x)) \(n(p[0].y)) \(n(p[1].x)) \(n(p[1].y)) \(n(p[2].x)) \(n(p[2].y))"
        case .closeSubpath: d += "Z"
        @unknown default: break
        }
    }
    return d
}

/// The web app bar's wordmark: the icon's front layer (the `de` glyphs, outlined, and the arch) in ink on no plate,
/// on the icon's own 5:3 canvas, so the bar crops and places it exactly as it did the PNG of that layer.
func wordmarkSVG(_ spec: Spec) -> String {
    let m = metrics(for: spec)
    let n = { (v: CGFloat) in String(format: "%.2f", v) }
    let glyphs = zip(m.glyphs, m.glyphX).map { glyph, x -> String in
        // Glyph space is y-up from the baseline; the SVG is y-down from the top.
        var place = CGAffineTransform(a: 1, b: 0, c: 0, d: -1, tx: x, ty: m.baselineY)
        return CTFontCreatePathForGlyph(m.font, glyph, &place).map(svgPath) ?? ""
    }.joined()
    let inner = CGRect(x: m.arch.minX + m.archStroke, y: m.arch.minY + m.archStroke,
                       width: m.arch.width - 2 * m.archStroke, height: m.arch.height - m.archStroke)
    let arch = Favicon.band(m.arch, radius: m.archRadius, counter: inner, counterRadius: m.archRadius - m.archStroke)
    return """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 \(n(m.canvas.width)) \(n(m.canvas.height))">
      <path fill="#f2efe9" d="\(glyphs)"/>
      <path fill="#f2efe9" d="\(arch)"/>
    </svg>

    """
}

print("Web app bar — the wordmark")
do {
    try wordmarkSVG(.icon(400)).write(toFile: "\(webDir)/den-mark.svg", atomically: true, encoding: .utf8)
    print("  svg  den-mark.svg")
} catch {
    FileHandle.standardError.write("error: cannot write den-mark.svg: \(error)\n".data(using: .utf8)!)
    exit(1)
}

/// A square plate carrying the whole wordmark and its light, for sizes where "den" is legible. `markScale` is
/// the design plate width per unit of canvas, so a larger one draws a larger mark (it spans 0.38 of the plate).
/// The floor light keeps the height it has against the baseline on the TV icon, whatever the square.
func squareMark(_ side: CGFloat, markScale: CGFloat, corner: CGFloat?) -> Spec {
    let tv = metrics(for: .icon(1000))
    let lightAboveBaseline = (tv.baselineY - tv.pool.midY) / 1000
    let plate = side * markScale
    var spec = Spec(canvas: CGSize(width: side, height: side), plateWidth: plate, typeFraction: 0.24,
                    poolBottomFraction: 0, cornerFraction: corner.map { $0 / markScale })
    let m = metrics(for: spec)
    let poolBottom = m.baselineY - lightAboveBaseline * plate + m.pool.height / 2
    spec.poolBottomFraction = (side - poolBottom) / plate
    return spec
}

print("Web icons — the wordmark")
render(squareMark(180, markScale: 1.4, corner: nil), to: "\(webDir)/apple-touch-icon.png", layers: flat)
render(squareMark(192, markScale: 1.4, corner: 0.22), to: "\(webDir)/icon-192.png", layers: flat)
render(squareMark(512, markScale: 1.4, corner: 0.22), to: "\(webDir)/icon-512.png", layers: flat)
// Maskable: the platform crops to a circle as small as 80% of the square, so the mark shrinks to stay inside it.
render(squareMark(512, markScale: 1.2, corner: nil), to: "\(webDir)/icon-maskable-512.png", layers: flat)

// iOS applies the system corner mask itself, so the asset is a square plate without baked-in rounding.
let mobileIconDir = "App/DenMobile/Assets.xcassets/AppIcon.appiconset"
try? FileManager.default.createDirectory(atPath: mobileIconDir, withIntermediateDirectories: true)
print("iOS App Icon")
render(squareMark(1024, markScale: 1.4, corner: nil), to: "\(mobileIconDir)/AppIcon.png", layers: flat)
