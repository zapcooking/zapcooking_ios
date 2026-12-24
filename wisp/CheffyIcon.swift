import SwiftUI

/// Cheffy — Zap Cooking's kitchen companion: a white toque with a big Zap
/// bolt over a plain, winking face. A port of the web `CheffyIcon.svelte`,
/// built from its SVG path data (viewBox 0 0 64 64) through `SvgPath` so it
/// matches the web and Android at any size.
///
/// It is one drawing at every size, so keep it simple — it's mostly seen at
/// 20–30 pt. Every mood winks and smiles except `.concerned`.
struct CheffyIcon: View {
    var size: CGFloat = 24
    var expression: Cheffy.Expression = .neutral

    private static let ink = Color(red: 0x3A / 255, green: 0x24 / 255, blue: 0x15 / 255)
    private static let skin = Color(red: 0xF8 / 255, green: 0xCD / 255, blue: 0xA6 / 255)
    /// Fixed Zap orange, not the theme primary: many accents are too pale to
    /// see on the white toque.
    private static let zapOrange = Color(red: 0xEC / 255, green: 0x47 / 255, blue: 0x00 / 255)

    var body: some View {
        let concerned = expression == .concerned
        Canvas { context, canvasSize in
            let s = min(canvasSize.width, canvasSize.height) / 64
            context.scaleBy(x: s, y: s)

            // Outline (a stroke behind the fills), then flat fills.
            let outline = StrokeStyle(lineWidth: 4.4, lineJoin: .round)
            for shape in [CheffyIconGeometry.head, CheffyIconGeometry.band, CheffyIconGeometry.crown] {
                context.stroke(shape, with: .color(Self.ink), style: outline)
            }
            context.fill(CheffyIconGeometry.head, with: .color(Self.skin))
            context.fill(CheffyIconGeometry.crown, with: .color(.white))
            context.fill(CheffyIconGeometry.band, with: .color(.white))
            // Brim: carries the outline across between hat and face.
            context.stroke(CheffyIconGeometry.brim, with: .color(Self.ink), lineWidth: 2.2)
            context.fill(CheffyIconGeometry.bolt, with: .color(Self.zapOrange))

            // Face.
            let line = StrokeStyle(lineWidth: 2.8, lineCap: .round)
            context.fill(CheffyIconGeometry.leftEye, with: .color(Self.ink))
            if concerned {
                context.fill(CheffyIconGeometry.rightEye, with: .color(Self.ink))
                context.stroke(CheffyIconGeometry.frown, with: .color(Self.ink), style: line)
            } else {
                context.stroke(CheffyIconGeometry.wink, with: .color(Self.ink), style: line)
                context.stroke(CheffyIconGeometry.smile, with: .color(Self.ink), style: line)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

/// The web SVG geometry, parsed once. Same coordinates as the web
/// `CheffyIcon.svelte` and Android `CheffyIcon.kt`; the crown's arcs are
/// written as cubic curves because `SvgPath` has no arc command.
nonisolated enum CheffyIconGeometry {
    static let head = SvgPath.parse(
        "M14 45.3 C14 37.84 20.04 31.8 27.5 31.8 H36.5 " +
            "C43.96 31.8 50 37.84 50 45.3 V46.3 C50 53.76 43.96 59.8 36.5 59.8 " +
            "H27.5 C20.04 59.8 14 53.76 14 46.3 Z"
    )
    static let band = SvgPath.parse("M17 25.8 H47 V32.6 H17 Z")
    static let crown = SvgPath.parse(
        "M15.63 26.6 C11.76 24.52 10.15 19.81 11.93 15.79 " +
            "C13.72 11.78 18.29 9.81 22.43 11.29 C23.71 7.07 27.59 4.19 32 4.19 " +
            "C36.41 4.19 40.29 7.07 41.57 11.29 " +
            "C45.71 9.81 50.28 11.78 52.07 15.79 " +
            "C53.85 19.81 52.24 24.52 48.37 26.6 Z"
    )
    static let brim = SvgPath.parse("M17 33.7 H47")

    /// The brand mark's bolt (382×382 space), drawn 24 units tall and 15%
    /// wider than the logo so it stays readable at small sizes.
    static let bolt = SvgPath.parse(
        "M256.47 170.22C255.44 168.04 253.31 166.69 250.9 166.69H208.99L208.79 166.43" +
            "L225.04 103.91C225.78 101.04 224.51 98.2101 221.87 96.8701" +
            "C219.23 95.5301 216.2 96.1601 214.32 98.4501L125.94 206.16" +
            "C124.41 208.02 124.1 210.53 125.13 212.7C126.16 214.88 128.29 216.23 130.7 216.23" +
            "H172.61L172.81 216.49L156.56 279.01C155.82 281.88 157.09 284.71 159.73 286.05" +
            "C160.65 286.52 161.62 286.75 162.57 286.75C164.34 286.75 166.06 285.96 167.28 284.47" +
            "L255.66 176.76C257.19 174.9 257.5 172.39 256.47 170.22Z"
    ).applying(
        CGAffineTransform(translationX: 32, y: 18.4)
            .scaledBy(x: 0.1447, y: 0.1258)
            .translatedBy(x: -190.8, y: -191.4)
    )

    static let leftEye = Path(ellipseIn: CGRect(x: 24.4 - 2.8, y: 42.6 - 2.8, width: 5.6, height: 5.6))
    static let rightEye = Path(ellipseIn: CGRect(x: 39.6 - 2.8, y: 42.6 - 2.8, width: 5.6, height: 5.6))
    static let wink = SvgPath.parse("M36 43.8 Q39.6 39.8 43.2 43.8")
    static let smile = SvgPath.parse("M27.4 51 Q32 56 36.6 51")
    static let frown = SvgPath.parse("M27.4 54 Q32 49.4 36.6 54")
}

/// Minimal SVG path-data parser — the absolute `M L H V C Q Z` subset the
/// Cheffy artwork and the Zc mark use (Android gets this from Compose's
/// `PathParser`; SwiftUI has no equivalent). Anything outside that subset
/// is a programmer error in the constant above, so it is skipped rather
/// than thrown. Unit-tested in `CheffyTests`.
nonisolated enum SvgPath {
    static func parse(_ d: String) -> Path {
        var path = Path()
        var command: Character = "M"
        var numbers: [CGFloat] = []
        var index = d.startIndex
        var current = CGPoint.zero
        var hasCurrent = false

        func line(_ p: CGPoint) {
            if hasCurrent { path.addLine(to: p) } else { path.move(to: p) }
            current = p
            hasCurrent = true
        }

        func flush() {
            switch command {
            case "M":
                if numbers.count >= 2 {
                    let p = CGPoint(x: numbers[0], y: numbers[1])
                    path.move(to: p)
                    current = p
                    hasCurrent = true
                    // Subsequent coordinate pairs after M are implicit L.
                    var i = 2
                    while i + 1 < numbers.count {
                        line(CGPoint(x: numbers[i], y: numbers[i + 1]))
                        i += 2
                    }
                }
            case "L":
                var i = 0
                while i + 1 < numbers.count {
                    line(CGPoint(x: numbers[i], y: numbers[i + 1]))
                    i += 2
                }
            case "H":
                for x in numbers { line(CGPoint(x: x, y: current.y)) }
            case "V":
                for y in numbers { line(CGPoint(x: current.x, y: y)) }
            case "C":
                var i = 0
                while i + 5 < numbers.count {
                    path.addCurve(
                        to: CGPoint(x: numbers[i + 4], y: numbers[i + 5]),
                        control1: CGPoint(x: numbers[i], y: numbers[i + 1]),
                        control2: CGPoint(x: numbers[i + 2], y: numbers[i + 3])
                    )
                    current = CGPoint(x: numbers[i + 4], y: numbers[i + 5])
                    i += 6
                }
            case "Q":
                var i = 0
                while i + 3 < numbers.count {
                    path.addQuadCurve(
                        to: CGPoint(x: numbers[i + 2], y: numbers[i + 3]),
                        control: CGPoint(x: numbers[i], y: numbers[i + 1])
                    )
                    current = CGPoint(x: numbers[i + 2], y: numbers[i + 3])
                    i += 4
                }
            case "Z", "z":
                path.closeSubpath()
            default:
                break
            }
            numbers.removeAll(keepingCapacity: true)
        }

        while index < d.endIndex {
            let ch = d[index]
            if ch.isLetter {
                flush()
                command = ch
                index = d.index(after: index)
            } else if ch == "-" || ch == "." || ch.isNumber {
                var end = d.index(after: index)
                while end < d.endIndex, d[end] == "." || d[end].isNumber {
                    end = d.index(after: end)
                }
                if let value = Double(d[index..<end]) { numbers.append(CGFloat(value)) }
                index = end
            } else {
                index = d.index(after: index)
            }
        }
        flush()
        return path
    }
}
