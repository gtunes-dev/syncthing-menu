// export-app-icon.swift — DEV TOOL
//
// Writes the app icon, Sources/AppIcon.icon, in full: the Icon Composer
// document (icon.json: background, layer order, glass, opacities, dark-mode
// fills) AND its SVG layers. This script is the icon's single source of
// truth — the .icon package is generated, so don't edit it by hand or in
// Icon Composer; change the numbers here and re-run. (Opening it in Icon
// Composer to preview is fine; port any change you like back into this
// file.) Run from the repo root:
//   swift Scripts/export-app-icon.swift
// actool compiles the .icon and generates the macOS ≤15 fallbacks from it.
//
// Design ("Selected"): one object — a menu panel whose highlighted item is
// Syncthing (the status-item ring mark + a label). The menu is the subject
// and Syncthing the detail, because the menu is what sets this app apart:
// an icon led by the ring reads as Syncthing's own (its logo is a ring with
// nodes on a cyan-blue tile). The deep blue background keeps the family
// colour while stepping away from Syncthing's cyan. The mark reuses the
// menu-bar icon's geometry (Scripts/render-status-icons.swift: Syncthing's
// node angles), so the app icon shows the menu that glyph opens.
//
// Sizing: proportions are tuned for 16 and 32 px (Finder lists, Login
// Items, the Full Disk Access list) — rows and the mark are heavier than
// they would be for a large-only icon.
//
// Dark mode: Icon Composer's automatic dark treatment tints white layers
// toward the background, which turned the white mark and label on the blue
// row nearly invisible. Both pin their fill to white for the dark
// appearance (fill-specializations).
//
// Geometry: the FULL 1024 canvas maps edge to edge onto the icon field (the
// system supplies the squircle mask). Icon Composer draws the FIRST layer
// listed on top.

import Foundation

// MARK: - Palette

let white = "srgb:1.00000,1.00000,1.00000,1.00000"
let rowGrey = "srgb:0.70000,0.74000,0.80000,1.00000"
let selectionBlue = "display-p3:0.10000,0.52000,0.88000,1.00000"
let backgroundTop = "display-p3:0.20000,0.42000,0.86000,1.00000"
let backgroundBottom = "display-p3:0.09000,0.16000,0.45000,1.00000"

// MARK: - Geometry

let panel = (x: 160.0, y: 200.0, w: 704.0, h: 624.0, corner: 88.0)
let rowH = 48.0                                  // every text-like bar
let rowX = panel.x + 96                          // text column
let selectionInset = 34.0
let selection = (x: panel.x + selectionInset, y: panel.y + 140,
                 w: panel.w - 2 * selectionInset, h: 212.0, corner: 56.0)
let selectionMid = selection.y + selection.h / 2

// The plain rows: one above the selection, two below (center y, width).
let rows: [(y: Double, w: Double)] = [
    (panel.y + 80, 300),
    (selection.y + selection.h + 80, 430),
    (selection.y + selection.h + 176, 270),
]

// The mark: ring + Syncthing's three nodes, at the start of the selection.
let markR = 62.0
let markStroke = 0.23 * markR
let markNodeR = 0.30 * markR
let markCenter = (x: selection.x + 122, y: selectionMid)
let nodeAngles = [-26.4, 166.0, 49.9]           // degrees, y-down (Syncthing logo)
let labelX = markCenter.x + markR + 52

// MARK: - SVG

func fmt(_ v: Double) -> String { String(format: "%.1f", v) }
func svg(_ body: String) -> String {
    "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 1024 1024\">" + body + "</svg>\n"
}
func rect(_ x: Double, _ y: Double, _ w: Double, _ h: Double, _ r: Double) -> String {
    "<rect x=\"\(fmt(x))\" y=\"\(fmt(y))\" width=\"\(fmt(w))\" height=\"\(fmt(h))\" rx=\"\(fmt(r))\" fill=\"#FFFFFF\"/>"
}
func bar(centerY y: Double, x: Double, width w: Double) -> String {
    rect(x, y - rowH / 2, w, rowH, rowH / 2)
}

// The ring is a FILLED annulus, not a stroked circle: actool's rasterizer for
// the macOS ≤15 fallback ignores fill="none" once the layer has a fill, and
// paints a stroked circle as a solid disc. The inner circle winds the other
// way, so the hole survives under either fill rule.
func circlePath(_ cx: Double, _ cy: Double, _ r: Double, clockwise: Bool) -> String {
    let s = clockwise ? 1 : 0
    return "M\(fmt(cx - r)),\(fmt(cy)) A\(fmt(r)),\(fmt(r)) 0 1,\(s) \(fmt(cx + r)),\(fmt(cy)) A\(fmt(r)),\(fmt(r)) 0 1,\(s) \(fmt(cx - r)),\(fmt(cy)) Z "
}
var mark = "<path fill=\"#FFFFFF\" fill-rule=\"evenodd\" d=\""
    + circlePath(markCenter.x, markCenter.y, markR + markStroke / 2, clockwise: true)
    + circlePath(markCenter.x, markCenter.y, markR - markStroke / 2, clockwise: false) + "\"/>"
for a in nodeAngles {
    let t = a * .pi / 180
    mark += "<circle cx=\"\(fmt(markCenter.x + markR * cos(t)))\" cy=\"\(fmt(markCenter.y + markR * sin(t)))\" r=\"\(fmt(markNodeR))\" fill=\"#FFFFFF\"/>"
}

// MARK: - Layers (top first, as Icon Composer lists them)

struct Layer {
    let name: String
    let body: String
    let fill: String
    var darkFill: String? = nil
    var glass = false
    var opacity: String? = nil              // decimal string: JSON keeps it exact
}

let layers = [
    Layer(name: "1-mark", body: mark, fill: white, darkFill: white),
    Layer(name: "2-label", body: bar(centerY: selectionMid, x: labelX, width: 330), fill: white, darkFill: white),
    Layer(name: "3-selection", body: rect(selection.x, selection.y, selection.w, selection.h, selection.corner),
          fill: selectionBlue),
    Layer(name: "4-rows", body: rows.map { bar(centerY: $0.y, x: rowX, width: $0.w) }.joined(), fill: rowGrey),
    Layer(name: "5-panel", body: rect(panel.x, panel.y, panel.w, panel.h, panel.corner), fill: white,
          glass: true, opacity: "0.97"),
]

func layerJSON(_ l: Layer) -> [String: Any] {
    var d: [String: Any] = ["image-name": "\(l.name).svg", "name": l.name]
    if let dark = l.darkFill {
        d["fill-specializations"] = [["value": ["solid": l.fill]],
                                     ["appearance": "dark", "value": ["solid": dark]]]
    } else {
        d["fill"] = ["solid": l.fill]
    }
    if l.glass { d["glass"] = true }
    if let o = l.opacity { d["opacity"] = NSDecimalNumber(string: o) }
    return d
}

let document: [String: Any] = [
    "fill": ["linear-gradient": [backgroundTop, backgroundBottom]],
    "groups": [[
        "layers": layers.map(layerJSON),
        "lighting": "combined",
        "shadow": ["kind": "neutral", "opacity": NSDecimalNumber(string: "0.6")],
    ]],
    "supported-platforms": ["squares": ["macOS"]],
]

// MARK: - Write

let iconDir = "Sources/AppIcon.icon"
let assetsDir = "\(iconDir)/Assets"
let fm = FileManager.default
guard fm.fileExists(atPath: iconDir) else {
    fatalError("run from the repo root (no \(iconDir) here)")
}
try? fm.removeItem(atPath: assetsDir)           // drop layers from any earlier design
try! fm.createDirectory(atPath: assetsDir, withIntermediateDirectories: true)
for l in layers {
    try! svg(l.body).write(toFile: "\(assetsDir)/\(l.name).svg", atomically: true, encoding: .utf8)
}
let json = try! JSONSerialization.data(withJSONObject: document, options: [.prettyPrinted, .sortedKeys])
try! (String(decoding: json, as: UTF8.self) + "\n").write(toFile: "\(iconDir)/icon.json", atomically: true, encoding: .utf8)
print("wrote \(iconDir): icon.json + \(layers.count) layers")
