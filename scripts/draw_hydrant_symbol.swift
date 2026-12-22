#!/usr/bin/env swift
// draw_hydrant_symbol.swift — Draws the app's fire hydrant symbol (SF Symbols
// has none) and writes it as an SF Symbols template into the asset catalog:
// NYCParking/NYCParking/Assets.xcassets/hydrant.symbolset/hydrant.svg.
//
// The hydrant is built from centerlines (dome and nut, collar, barrel, side
// and front outlets, base), stroked at the three weights a variable template
// needs: Ultralight-S, Regular-S and Black-S. Every weight comes out with the
// same path structure, which Xcode needs to blend between them for the other
// weights and scales. The strokes (2, 7 and 12 units at 100 pt) and size match
// Apple's own symbols at the small scale.
//
// Usage (from the repository root, on a Mac):
//
//     swift scripts/draw_hydrant_symbol.swift [--out PATH] [--preview PNG]
//
// --preview also draws the hydrant beside Apple symbols at each weight, and at
// list size, to judge a change by eye.

import AppKit

var outPath = "NYCParking/NYCParking/Assets.xcassets/hydrant.symbolset/hydrant.svg"
var previewPath: String?
var args = CommandLine.arguments.dropFirst()
while let arg = args.popFirst() {
    switch arg {
    case "--out": outPath = args.popFirst() ?? outPath
    case "--preview": previewPath = args.popFirst()
    default: print("Unknown argument \(arg)"); exit(2)
    }
}

// MARK: Drawing

/// Builds a path and its SVG commands together. Units: the template's small
/// scale at 100 pt, y negative upward, baseline at 0. Everything is scaled by
/// `scale` about y = `centerY`.
struct Pen {
    var commands: [String] = []
    var path = CGMutablePath()
    var scale = 1.0, centerY = 0.0

    private func place(_ x: Double, _ y: Double) -> CGPoint {
        CGPoint(x: x * scale, y: (y - centerY) * scale + centerY)
    }
    mutating func move(_ x: Double, _ y: Double) {
        let p = place(x, y); path.move(to: p); commands.append("M\(Self.n(p.x)) \(Self.n(p.y))")
    }
    mutating func line(_ x: Double, _ y: Double) {
        let p = place(x, y); path.addLine(to: p); commands.append("L\(Self.n(p.x)) \(Self.n(p.y))")
    }
    mutating func curve(_ x1: Double, _ y1: Double, _ x2: Double, _ y2: Double, _ x: Double, _ y: Double) {
        let c1 = place(x1, y1), c2 = place(x2, y2), p = place(x, y)
        path.addCurve(to: p, control1: c1, control2: c2)
        commands.append("C\(Self.n(c1.x)) \(Self.n(c1.y)) \(Self.n(c2.x)) \(Self.n(c2.y)) \(Self.n(p.x)) \(Self.n(p.y))")
    }
    mutating func close() { path.closeSubpath(); commands.append("Z") }

    static func n(_ v: Double) -> String { String(format: "%.4g", v) }
}

/// Bézier handle length for a quarter circle.
let kappa = 0.5523

/// A rounded rectangle; radii top-left, top-right, bottom-right, bottom-left.
/// Clockwise on screen, or counterclockwise for a hole. Every corner is drawn
/// as a curve, however small, so the structure never depends on the weight.
func roundedRect(_ p: inout Pen, _ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double,
                 _ r: [Double], hole: Bool = false) {
    let (tl, tr, br, bl) = (r[0], r[1], r[2], r[3]), k = kappa
    if !hole {
        p.move(x0 + tl, y0); p.line(x1 - tr, y0); p.curve(x1 - tr + k * tr, y0, x1, y0 + tr - k * tr, x1, y0 + tr)
        p.line(x1, y1 - br); p.curve(x1, y1 - br + k * br, x1 - br + k * br, y1, x1 - br, y1)
        p.line(x0 + bl, y1); p.curve(x0 + bl - k * bl, y1, x0, y1 - bl + k * bl, x0, y1 - bl)
        p.line(x0, y0 + tl); p.curve(x0, y0 + tl - k * tl, x0 + tl - k * tl, y0, x0 + tl, y0); p.close()
    } else {
        p.move(x0 + tl, y0); p.curve(x0 + tl - k * tl, y0, x0, y0 + tl - k * tl, x0, y0 + tl)
        p.line(x0, y1 - bl); p.curve(x0, y1 - bl + k * bl, x0 + bl - k * bl, y1, x0 + bl, y1)
        p.line(x1 - br, y1); p.curve(x1 - br + k * br, y1, x1, y1 - br + k * br, x1, y1 - br)
        p.line(x1, y0 + tr); p.curve(x1, y0 + tr - k * tr, x1 - tr + k * tr, y0, x1 - tr, y0)
        p.line(x0 + tl, y0); p.close()
    }
}

/// An outline `w` wide along a rounded-rectangle centerline.
func outline(_ p: inout Pen, _ x0: Double, _ y0: Double, _ x1: Double, _ y1: Double,
             _ r: [Double], _ w: Double) {
    let h = w / 2
    roundedRect(&p, x0 - h, y0 - h, x1 + h, y1 + h, r.map { $0 + h })
    roundedRect(&p, x0 + h, y0 + h, x1 - h, y1 - h, r.map { max($0 - h, 0.3) }, hole: true)
}

/// A ring `w` wide along a circle.
func ring(_ p: inout Pen, _ cx: Double, _ cy: Double, _ r: Double, _ w: Double) {
    let h = w / 2, inner = max(r - h, 0.3)
    roundedRect(&p, cx - r - h, cy - r - h, cx + r + h, cy + r + h, Array(repeating: r + h, count: 4))
    roundedRect(&p, cx - inner, cy - inner, cx + inner, cy + inner, Array(repeating: inner, count: 4), hole: true)
}

/// Drawn 15% under size, then scaled up with thinner strokes, so it stands as
/// tall as Apple's symbols with their stroke weights.
let grow = 1.15

/// The hydrant with strokes `weight` units wide, centered on x = 0.
func hydrant(weight: Double) -> Pen {
    var p = Pen(); p.scale = grow; p.centerY = -36.5
    let w = weight / grow, h = w / 2
    let baseY = -4.0, collarY = -45.0, barrel = 17.5, outletY = -24.0
    let domeR = 15.0, domeTop = collarY - 21.0
    // Dome: a half capsule on the collar
    outline(&p, -domeR, domeTop, domeR, collarY, [domeR, domeR, 0.3, 0.3], w)
    // Nut on top
    roundedRect(&p, -5 - h * 0.6, domeTop - 5.5 - h, 5 + h * 0.6, domeTop, [2.2 + h * 0.5, 2.2 + h * 0.5, 0.3, 0.3])
    // Barrel
    outline(&p, -barrel, collarY, barrel, baseY, [0.3, 0.3, 0.3, 0.3], w)
    // Collar and base: bars with round ends
    roundedRect(&p, -23.5 - h, collarY - h, 23.5 + h, collarY + h, Array(repeating: h, count: 4))
    let baseH = h + 1
    roundedRect(&p, -25 - h, baseY - baseH, 25 + h, baseY + baseH, Array(repeating: baseH, count: 4))
    // Side outlets: stubby rounded nubs
    let nubH = 5.0 + h, nubOut = 6.5 + h, nubR = 3.5 + h * 0.6
    roundedRect(&p, barrel + 0.3, outletY - nubH, barrel + h + nubOut, outletY + nubH, [0.3, nubR, nubR, 0.3])
    roundedRect(&p, -barrel - h - nubOut, outletY - nubH, -barrel - 0.3, outletY + nubH, [nubR, 0.3, 0.3, nubR])
    // Front outlet
    ring(&p, 0, outletY, 6.5 - h * 0.25, w * 0.8)
    return p
}

/// Template variants and their stroke widths, matching Apple's at 100 pt.
let weights: [(name: String, stroke: Double)] = [("Ultralight-S", 2), ("Regular-S", 7), ("Black-S", 12)]
let pens = weights.map { hydrant(weight: $0.stroke) }

let structures = Set(pens.map { $0.commands.map { String($0.prefix(1)) }.joined() })
guard structures.count == 1 else { print("The weights don't share one path structure; Xcode can't blend them."); exit(1) }

// MARK: Template

func templateSVG() -> String {
    let sideBearing = 4.0
    // Where the template's Notes label each weight's column.
    let columns = ["Ultralight-S": 559.711, "Regular-S": 1449.84, "Black-S": 2933.4]
    var margins = "", symbols = ""
    for (variant, pen) in zip(weights, pens).reversed() {
        let bounds = pen.path.boundingBoxOfPath
        let half = max(-bounds.minX, bounds.maxX) + sideBearing
        let left = columns[variant.name]! - half
        // Shift right so x runs from 0 at the left margin.
        let d = pen.commands.map { command -> String in
            let numbers = command.dropFirst().split(separator: " ").compactMap { Double($0) }
            let shifted = numbers.enumerated().map { i, v in i % 2 == 0 ? v + half : v }
            return command.prefix(1) + shifted.map(Pen.n).joined(separator: " ")
        }.joined()
        margins += """
          <line id="left-margin-\(variant.name)" style="fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;" x1="\(left)" x2="\(left)" y1="600.785" y2="720.121"/>
          <line id="right-margin-\(variant.name)" style="fill:none;stroke:#00AEEF;stroke-width:0.5;opacity:1.0;" x1="\(left + 2 * half)" x2="\(left + 2 * half)" y1="600.785" y2="720.121"/>

        """
        symbols += """
          <g id="\(variant.name)" transform="matrix(1 0 0 1 \(left) 696)">
           <path class="monochrome-0 multicolor-0:tintColor hierarchical-0:primary SFSymbolsPreview007AFF" d="\(d)"/>
          </g>

        """
    }
    return """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE svg PUBLIC "-//W3C//DTD SVG 1.1//EN" "http://www.w3.org/Graphics/SVG/1.1/DTD/svg11.dtd">
    <svg version="1.1" xmlns="http://www.w3.org/2000/svg" xmlns:xlink="http://www.w3.org/1999/xlink" width="3300" height="2200">
     <!--A fire hydrant, drawn for NYC Parking. Template v.4.0-->
     <style>.monochrome-0 {fill:#000000}
    .multicolor-0:tintColor {fill:#007AFF}
    .hierarchical-0:primary {fill:#212121}
    .SFSymbolsPreview007AFF {fill:#007AFF;opacity:1.0}
    </style>
     <g id="Notes">
      <rect height="2200" id="artboard" style="fill:white;opacity:1" width="3300" x="0" y="0"/>
      <text id="template-version" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" transform="matrix(1 0 0 1 3036 1933)">Template v.4.0</text>
      <text id="descriptive-name" style="stroke:none;fill:black;font-family:sans-serif;font-size:13;text-anchor:end;" transform="matrix(1 0 0 1 3036 1969)">hydrant</text>
     </g>
     <g id="Guides">
      <line id="Baseline-S" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="696" y2="696"/>
      <line id="Capline-S" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="625.541" y2="625.541"/>
      <line id="Baseline-M" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="1126" y2="1126"/>
      <line id="Capline-M" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="1055.54" y2="1055.54"/>
      <line id="Baseline-L" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="1556" y2="1556"/>
      <line id="Capline-L" style="fill:none;stroke:#27AAE1;opacity:1;stroke-width:0.5;" x1="263" x2="3036" y1="1485.54" y2="1485.54"/>
    \(margins) </g>
     <g id="Symbols">
    \(symbols) </g>
    </svg>

    """
}

try! templateSVG().write(toFile: outPath, atomically: true, encoding: .utf8)
print("Wrote \(outPath)")

// MARK: Preview

/// The hydrant beside Apple symbols at ultralight, regular and black, at list
/// size, and large next to the extinguisher.
func drawPreview(to path: String) {
    let width = 1400, height = 820
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: height, bitsPerSample: 8,
                               samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB,
                               bytesPerRow: 0, bitsPerPixel: 0)!
    NSGraphicsContext.saveGraphicsState()
    let graphics = NSGraphicsContext(bitmapImageRep: rep)!
    NSGraphicsContext.current = graphics
    let ctx = graphics.cgContext
    ctx.setFillColor(NSColor(white: 0.07, alpha: 1).cgColor)
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let blue = NSColor.systemBlue
    // AppKit's y runs up: flip the hydrant so its baseline sits at `baseline`.
    func drawHydrant(_ pen: Pen, x: Double, baseline: Double, scale: Double) {
        ctx.saveGState(); ctx.translateBy(x: x, y: baseline); ctx.scaleBy(x: scale, y: -scale)
        ctx.addPath(pen.path); ctx.setFillColor(blue.cgColor); ctx.fillPath(using: .winding); ctx.restoreGState()
    }
    func drawSymbol(_ name: String, _ weight: NSFont.Weight, x: Double, centerY: Double, size: Double) {
        let config = NSImage.SymbolConfiguration(pointSize: size, weight: weight, scale: .small)
            .applying(.init(paletteColors: [blue]))
        guard let image = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(config) else { return }
        image.draw(in: NSRect(x: x - image.size.width / 2, y: centerY - image.size.height / 2,
                              width: image.size.width, height: image.size.height))
    }
    let references = ["fire.extinguisher", "spigot", "timer", "steeringwheel", "drop", "box.truck"]
    for (i, weight) in [NSFont.Weight.ultraLight, .regular, .black].enumerated() {
        let rowCenter = Double(height) - 130 - Double(i) * 190
        drawHydrant(pens[i], x: 110, baseline: rowCenter - 35.2, scale: 1)
        for (j, name) in references.enumerated() {
            drawSymbol(name, weight, x: 300 + Double(j) * 170, centerY: rowCenter, size: 100)
        }
    }
    drawHydrant(pens[1], x: 110, baseline: 60 - 35.2 * 0.3, scale: 0.3)
    for (j, name) in ["steeringwheel", "timer", "calendar.badge.checkmark", "spigot", "box.truck"].enumerated() {
        drawSymbol(name, .regular, x: 200 + Double(j) * 90, centerY: 60, size: 30)
    }
    drawHydrant(pens[1], x: 1290, baseline: 450, scale: 2.2)
    NSGraphicsContext.restoreGraphicsState()
    try! rep.representation(using: .png, properties: [:])!.write(to: URL(fileURLWithPath: path))
    print("Wrote \(path)")
}

if let previewPath { drawPreview(to: previewPath) }
